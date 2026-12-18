defmodule OpsCenter.Jobs.DepPackageChecker do
  @moduledoc """
  B-058: fetch advisory and freshness data from hex.pm for all known packages.

  Runs every 15 minutes. Each tick processes up to 50 stale packages
  (last_checked_at IS NULL or older than 24h). Rate-limit: ~3 req/min average,
  well within hex.pm's unauthenticated 100 req/min limit.

  For each stale package:
  1. GET https://hex.pm/api/packages/:name — update latest_version + last_checked_at.
  2. For each locked version of this package across all current snapshots:
     GET https://hex.pm/api/packages/:name/releases/:version — upsert advisories.
  3. Fire DepVulnerable finding for any newly inserted advisory.

  `register_packages_from_snapshot/1` is called from DependencySnapshot.create's
  after_action to seed the cache table with new dep names immediately after a build.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias OpsCenter.Domain.DependencySnapshot
  alias OpsCenter.Domain.DepPackageAdvisory
  alias OpsCenter.Domain.DepPackageCache

  require Logger

  @batch_size 50
  @hex_api "https://hex.pm/api"

  # B-1071: advisories come from OSV.dev, for BOTH ecosystems.
  #
  # hex.pm only knows Elixir. Querying it for npm names was not merely useless,
  # it was WRONG: the npm packages `watcher` and `oxide` resolved to unrelated
  # Hex packages of the same name, so their `latest_version` was compared against
  # a different project entirely, and any advisory on those Hex packages would
  # have been attributed to the npm dependency. 55 of the first 57 npm lookups
  # came back `not_on_hex`; the two that did not were both false matches.
  #
  # OSV.dev covers npm AND Hex, needs no credentials, and is version-aware — we
  # ask "is THIS version affected" and it answers, so there is no client-side
  # range matching to get wrong. It also surfaces EEF (Erlang Ecosystem
  # Foundation) advisories that hex.pm's own release endpoint does not.
  @osv_api "https://api.osv.dev/v1"

  # OSV's batch endpoint accepts up to 1000 queries per call, mixed ecosystems
  # included — which is what makes OS-level scale affordable: ~1,400 packages
  # (478 language + ~690 host + ~92 per guest image) is two calls, not 1,400.
  # Batch responses are ABBREVIATED (`{id, modified}` only), so details come from
  # a second fetch, once per DISTINCT advisory id rather than per package. Almost
  # every package is clean, so that second phase is usually empty.
  @osv_batch_size 1000

  # Guests are pinned to an Alpine minor series; OSV keys advisories by that
  # series (`Alpine:v3.21`), not the patch level.
  @default_alpine_release "3.21"
  @req_timeout 15_000

  @impl Oban.Worker
  def perform(_job) do
    stale = load_stale_packages(@batch_size)

    if stale == [] do
      Logger.debug("DepPackageChecker: all packages fresh, nothing to do")
    else
      Logger.info("DepPackageChecker: checking #{length(stale)} stale packages")
      locked_versions = load_all_locked_versions()

      # Registry metadata is per-package and hex-only; advisories are batched
      # across every (package, version) at once.
      Enum.each(stale, &refresh_registry_metadata/1)
      scan_advisories_batched(stale, locked_versions)
    end

    :ok
  end

  @doc """
  Bulk-register dep names from a freshly-created DependencySnapshot so they
  appear in dep_package_cache within seconds of a build completing.
  Called from DependencySnapshot.create after_action.
  """
  def register_packages_from_snapshot(%{elixir_lock: nil, js_lock: nil}), do: :ok

  def register_packages_from_snapshot(snapshot) do
    elixir_names =
      if is_map(snapshot.elixir_lock) do
        Map.keys(snapshot.elixir_lock)
      else
        []
      end

    js_names =
      if is_map(snapshot.js_lock) do
        Map.keys(snapshot.js_lock)
      else
        []
      end

    elixir_inputs = Enum.map(elixir_names, &%{name: &1, ecosystem: :elixir})
    js_inputs = Enum.map(js_names, &%{name: &1, ecosystem: :javascript})

    Enum.each(elixir_inputs ++ js_inputs, fn input ->
      DepPackageCache.register_bulk(input, authorize?: false)
    end)

    :ok
  rescue
    err ->
      Logger.warning("DepPackageChecker.register_packages_from_snapshot failed: #{Exception.message(err)}")

      :ok
  end

  # --- Private ---

  defp load_stale_packages(limit) do
    case DepPackageCache.list_stale(authorize?: false) do
      {:ok, packages} -> Enum.take(packages, limit)
      _ -> []
    end
  end

  defp load_all_locked_versions do
    # Build a map of %{package_name => [version, ...]} across all snapshots.
    case Ash.read(DependencySnapshot, authorize?: false) do
      {:ok, snapshots} ->
        Enum.reduce(snapshots, %{}, fn snapshot, acc ->
          acc
          |> accumulate_lock(snapshot.elixir_lock)
          |> accumulate_lock(snapshot.js_lock)
        end)

      _ ->
        %{}
    end
  end

  defp accumulate_lock(acc, nil), do: acc

  defp accumulate_lock(acc, lock) when is_map(lock) do
    Enum.reduce(lock, acc, fn {name, version}, a ->
      Map.update(a, name, [version], fn existing ->
        if version in existing, do: existing, else: [version | existing]
      end)
    end)
  end

  # Elixir is the only ecosystem with a registry we consult for `latest_version`
  # (the freshness half, which OSV does not provide).
  defp refresh_registry_metadata(%{ecosystem: :elixir} = pkg) do
    case fetch_package_info(pkg.name) do
      {:ok, info} ->
        update_cache(pkg, info)

      {:error, :not_found} ->
        mark_not_on_hex(pkg)

      {:error, reason} ->
        Logger.warning("DepPackageChecker: failed to fetch #{pkg.name}: #{inspect(reason)}")
    end
  rescue
    err ->
      Logger.warning("DepPackageChecker: error checking #{pkg.name}: #{Exception.message(err)}")
  end

  # npm and Alpine: hex.pm is NOT consulted — see the @osv_api note for the false
  # matches that produced. `latest_version` stays nil rather than wrong, so
  # DepOutdated is quiet for them instead of comparing against another project.
  defp refresh_registry_metadata(pkg) do
    mark_checked_no_registry(pkg)
  rescue
    err ->
      Logger.warning("DepPackageChecker: error checking #{pkg.name}: #{Exception.message(err)}")
  end

  # ── OSV.dev advisory lookup ────────────────────────────────────────────────
  #
  # This replaces the former `check_version_advisories/3` + `upsert_advisory/4`,
  # which read `security_advisories` from hex.pm's release endpoint. That path
  # covered Elixir only and, per the @osv_api note, was actively wrong when
  # pointed at npm names. OSV serves both ecosystems from one query.

  @doc false
  # Phase 1: one batched call per 1000 targets, answering only WHICH are affected
  # and by which advisory ids. Phase 2: fetch each DISTINCT id once and apply it
  # to every target that named it. One GHSA commonly affects several
  # packages/versions, and a clean package costs nothing in phase 2 at all.
  def scan_advisories_batched(pkgs, locked_versions) do
    targets =
      for pkg <- pkgs,
          version <- Map.get(locked_versions, pkg.name, []),
          do: {pkg.name, pkg.ecosystem, version}

    hits =
      targets
      |> Enum.chunk_every(@osv_batch_size)
      |> Enum.flat_map(&osv_batch_hits/1)

    if hits != [] do
      details =
        hits
        |> Enum.map(fn {_target, id} -> id end)
        |> Enum.uniq()
        |> Map.new(fn id -> {id, osv_fetch_vuln(id)} end)

      Enum.each(hits, fn {{name, eco, version}, id} ->
        case Map.get(details, id) do
          {:ok, vuln} ->
            upsert_osv_advisory(name, eco, version, vuln)

          _ ->
            Logger.warning("DepPackageChecker: could not fetch OSV detail for #{id}")
        end
      end)
    end
  end

  # Results come back positionally, so they are zipped against the targets that
  # produced them.
  defp osv_batch_hits(targets) do
    queries =
      Enum.map(targets, fn {name, eco, version} ->
        %{package: %{name: name, ecosystem: osv_ecosystem(eco)}, version: version}
      end)

    case Req.post("#{@osv_api}/querybatch",
           json: %{queries: queries},
           receive_timeout: @req_timeout,
           retry: :transient,
           max_retries: 2
         ) do
      {:ok, %Req.Response{status: 200, body: %{"results" => results}}} when is_list(results) ->
        targets
        |> Enum.zip(results)
        |> Enum.flat_map(fn {target, result} ->
          for %{"id" => id} <- Map.get(result, "vulns") || [], do: {target, id}
        end)

      {:ok, %Req.Response{status: status}} ->
        Logger.warning("DepPackageChecker: OSV batch failed http=#{status} for #{length(targets)} targets")

        []

      {:error, reason} ->
        Logger.warning("DepPackageChecker: OSV batch failed: #{inspect(reason)}")
        []
    end
  end

  defp osv_fetch_vuln(id) do
    case Req.get("#{@osv_api}/vulns/#{URI.encode(id)}",
           receive_timeout: @req_timeout,
           retry: :transient,
           max_retries: 2
         ) do
      {:ok, %Req.Response{status: 200, body: %{} = vuln}} -> {:ok, vuln}
      {:ok, %Req.Response{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Ecosystem as stored on a row (the schema constrains it to a plain atom)."
  def store_ecosystem({:alpine, _release}), do: :alpine
  def store_ecosystem(eco), do: eco

  @doc "Our ecosystem atom -> the OSV ecosystem name. Pure; public for testing."
  def osv_ecosystem(:elixir), do: "Hex"
  def osv_ecosystem(:javascript), do: "npm"
  # Guest OS: the apk contents of the Alpine images the apps actually run on —
  # base packages PLUS each repo's `packages` file extras, which are installed
  # into the rootfs and so appear in `apk info -v` alongside the base.
  def osv_ecosystem({:alpine, release}), do: "Alpine:v#{release}"
  def osv_ecosystem(:alpine), do: "Alpine:v#{@default_alpine_release}"

  defp upsert_osv_advisory(package_name, ecosystem, version, %{"id" => id} = vuln) when is_binary(id) do
    attrs = %{
      package_name: package_name,
      # `{:alpine, "3.21"}` carries the release only so OSV can be asked the
      # right question; the row stores the plain atom the schema constrains.
      ecosystem: store_ecosystem(ecosystem),
      version: version,
      ghsa_id: id,
      cve_aliases: Map.get(vuln, "aliases", []),
      summary: Map.get(vuln, "summary") || Map.get(vuln, "details"),
      # OSV reports severity as a CVSS VECTOR, not a number. Computing a base
      # score from the vector is not worth the risk of getting it wrong, so the
      # numeric column stays nil and the rating carries the signal.
      cvss_score: nil,
      cvss_rating: osv_rating(vuln),
      affected_range: osv_range(vuln),
      html_url: osv_url(vuln),
      published_at: parse_dt(Map.get(vuln, "published")),
      withdrawn_at: parse_dt(Map.get(vuln, "withdrawn")),
      last_seen_at: DateTime.utc_now()
    }

    case DepPackageAdvisory.upsert(attrs, authorize?: false) do
      {:ok, _advisory} ->
        # B-1433: this used to call `fire_advisory_alert/1`, which raised a
        # DepVulnerable finding keyed on a BARE `package@version` with no
        # project prefix. Two problems, both structural:
        #
        #   * UNATTRIBUTABLE. "req@0.5.17 has an advisory" does not say which
        #     project ships it, so nobody can act on it without going and
        #     looking. The freshness sweep's `project/package@version` does.
        #   * UNRESOLVABLE. Nothing could ever close those alerts. B-1430 gave
        #     resolution to the freshness sweep, which deliberately only
        #     touches keys it owns (fence 3) — so a bare key would sit active
        #     forever even after the dependency was fixed. hpax@1.0.3 and
        #     req@0.5.17/0.5.18 were exactly that, and the original B-1071
        #     handover already listed them as leftovers nobody could clear.
        #
        # Alerting now belongs solely to DependencyFreshnessCheck, which is
        # project-scoped, ecosystem-aware (B-1432) and can both raise AND
        # resolve. This job keeps its real responsibility — refreshing the
        # advisory cache from OSV — and simply asks for a sweep, so the
        # sub-daily latency that made per-advisory alerting attractive is kept
        # without the unattributable alerts.
        request_freshness_sweep()

      {:error, reason} ->
        Logger.warning("DepPackageChecker: upsert OSV advisory failed: #{inspect(reason)}")
    end
  end

  defp upsert_osv_advisory(package_name, _ecosystem, version, _vuln) do
    Logger.debug("DepPackageChecker: OSV entry without an id for #{package_name}@#{version}")
    :ok
  end

  # Coalesced: a batch discovering twenty new advisories asks for ONE sweep,
  # not twenty. Best-effort — a queue problem must not fail advisory ingestion,
  # which is this job's actual product.
  defp request_freshness_sweep do
    %{}
    |> OpsCenter.Jobs.DependencyFreshnessCheck.new(unique: [period: 300])
    |> Oban.insert()

    :ok
  rescue
    e ->
      Logger.warning("DepPackageChecker: could not enqueue freshness sweep: #{Exception.message(e)}")

      :ok
  end

  # GitHub-sourced entries carry `database_specific.severity`
  # (LOW/MODERATE/HIGH/CRITICAL). Others — notably EEF advisories for Elixir —
  # carry only a CVSS vector and no band at all. `"unknown"` rather than nil is
  # deliberate: OSV was asked about the EXACT version we run and answered yes,
  # so the finding is real even when unclassified, and the freshness sweep
  # must not drop it for want of a label. B-1433: note that this job no longer
  # alerts directly — a "low" band is no longer silently discarded here, it is
  # carried into the advisory row and DependencyFreshnessCheck renders it as
  # :info (B-1432).
  @doc """
  Severity band for an OSV entry. Pure; public so the mapping is testable
  against real API payloads without a network call.
  """
  def osv_rating(vuln) do
    case get_in(vuln, ["database_specific", "severity"]) do
      s when is_binary(s) -> String.downcase(s)
      _ -> "unknown"
    end
  end

  # "introduced 4.0.0, fixed 4.17.21" — readable in the alert without making the
  # reader open the advisory to learn whether an upgrade exists.
  @doc "Human-readable affected range from an OSV entry. Pure; public for testing."
  def osv_range(vuln) do
    vuln
    |> Map.get("affected", [])
    |> Enum.flat_map(fn aff -> Map.get(aff, "ranges", []) end)
    |> Enum.flat_map(fn range -> Map.get(range, "events", []) end)
    |> Enum.flat_map(fn
      %{"introduced" => v} -> ["introduced #{v}"]
      %{"fixed" => v} -> ["fixed #{v}"]
      %{"last_affected" => v} -> ["last_affected #{v}"]
      _ -> []
    end)
    |> Enum.uniq()
    |> case do
      [] -> nil
      parts -> Enum.join(parts, ", ")
    end
  end

  @doc "Best advisory URL for an OSV entry. Pure; public for testing."
  def osv_url(vuln) do
    refs = Map.get(vuln, "references", [])

    advisory = Enum.find(refs, &(Map.get(&1, "type") == "ADVISORY"))

    cond do
      is_map(advisory) -> Map.get(advisory, "url")
      refs != [] -> refs |> List.first() |> Map.get("url")
      true -> "https://osv.dev/vulnerability/#{Map.get(vuln, "id")}"
    end
  end

  # npm has no hex presence by definition, so `not_on_hex` would be a
  # meaningless "anomaly" on every JS row. Record only that we looked.
  defp mark_checked_no_registry(pkg) do
    case DepPackageCache.mark_checked(
           pkg,
           %{not_on_hex: false, last_checked_at: DateTime.utc_now()},
           authorize?: false
         ) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("DepPackageChecker: mark_checked failed: #{inspect(reason)}")
    end
  end

  defp fetch_package_info(name) do
    case Req.get("#{@hex_api}/packages/#{URI.encode(name)}",
           receive_timeout: @req_timeout,
           retry: :transient,
           max_retries: 2
         ) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        latest = body |> Map.get("releases", []) |> List.first() |> Map.get("version")
        {:ok, %{latest_version: latest}}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: 429}} ->
        Logger.warning("DepPackageChecker: rate-limited by hex.pm for #{name}")
        {:error, :rate_limited}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_cache(pkg, %{latest_version: latest}) do
    attrs = %{
      latest_version: latest,
      hex_url: "https://hex.pm/packages/#{pkg.name}",
      advisories_url: "https://hex.pm/packages/#{pkg.name}/advisories",
      not_on_hex: false,
      last_checked_at: DateTime.utc_now()
    }

    case DepPackageCache.mark_checked(pkg, attrs, authorize?: false) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("DepPackageChecker: cache update failed: #{inspect(reason)}")
    end
  end

  defp mark_not_on_hex(pkg) do
    case DepPackageCache.mark_checked(
           pkg,
           %{not_on_hex: true, last_checked_at: DateTime.utc_now()},
           authorize?: false
         ) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("DepPackageChecker: not_on_hex mark failed: #{inspect(reason)}")
    end
  end

  defp parse_dt(nil), do: nil

  defp parse_dt(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end
end

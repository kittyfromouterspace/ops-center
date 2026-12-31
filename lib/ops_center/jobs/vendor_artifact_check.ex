defmodule OpsCenter.Jobs.VendorArtifactCheck do
  @moduledoc """
  B-1483: **currency and advisories for the artifacts we install by URL.**

  ## What this closes

  The layer between the package managers. dpkg is `HostPackageScan`'s, apk is
  `GuestPackageScan`'s, Hex and npm are `DepPackageChecker`'s. Firecracker,
  Meilisearch, VictoriaLogs, Tarsnap and the asdf toolchain are in
  none of them — and the toolchain compiles every release the fleet ships, so
  it is a supply-chain position over everything deployed.

  Ten artifacts, declared in `OpsCenter.Security.VendorArtifacts`. On the day
  this shipped they were 8 (firecracker), 41 (meilisearch) and 5 (victorialogs)
  minor versions behind, with two published advisories against firecracker that
  nothing had ever consulted.

  ## Per-artifact, not per-host

  Unlike `HostPackageScan` and `FalcoCurrencyCheck`, this scopes findings to the
  ARTIFACT rather than to `(host, artifact)`. The pin is fleet-wide — one line
  in an Ansible default — so a per-host finding would be the same fact repeated
  five times, and "bump the pin" is one action, not five.

  The cost of that choice is real and worth naming: this reports what the pin
  DECLARES, not what each host actually has. Pin-versus-installed drift is a
  separate blind spot and this job cannot see it. `VendorArtifacts` says so, and
  the manifest test fences the pin against Ansible so at least the declaration
  cannot rot unnoticed. Reporting observed versions needs a fusebox-side
  inventory; it is the obvious follow-up.

  ## Refusing to act on partial data

  The same fences as everywhere else in this programme, and they matter more
  here because two independent upstreams are consulted per artifact:

    * an upstream fetch fails -> that artifact's CURRENCY finding is held, not
      resolved. "GitHub was rate-limited" must never read as "we are current".
    * an advisory fetch fails -> that artifact's ADVISORY finding is held.
    * the two axes are held independently, so a rate limit on one does not
      silently clear the other.
    * only artifacts actually resolved on an axis have that axis's findings
      resolved.

  B-1482 is why this is spelled out rather than assumed: there, a rule with no
  data raised nothing and 75 pending upgrades sat invisible on the fleet's two
  most important hosts.
  """

  use Oban.Worker, queue: :default, max_attempts: 2

  alias OpsCenter.Domain.AdvisoryWaiver
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.VendorArtifactStale
  alias OpsCenter.Security.UpstreamRelease
  alias OpsCenter.Security.VendorArtifacts

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    results = Enum.map(VendorArtifacts.checkable(), &check/1)

    findings = Enum.flat_map(results, & &1.findings)
    covered = results |> Enum.flat_map(& &1.covered) |> MapSet.new()

    log_unfeedable()

    if findings != [] do
      Logger.info("VendorArtifactCheck: submitting #{length(findings)} finding(s)")
      AlertManager.submit_findings(findings)
    end

    resolve_fixed(covered, findings)

    Logger.info(
      "VendorArtifactCheck: #{MapSet.size(covered)} scope(s) covered, " <>
        "#{length(findings)} outstanding"
    )

    :ok
  end

  # An axis nothing can check is a fact worth stating on every run. Silence here
  # would make "no feed exists" indistinguishable from "checked and clean" — the
  # B-1433 shape, and the one this whole programme keeps tripping over.
  #
  # Reported per AXIS, not per artifact: `nodejs` has a working freshness feed
  # and no advisory feed, so an artifact-level report would show it as covered
  # while half of it is unchecked.
  defp log_unfeedable do
    case VendorArtifacts.unchecked_axes() do
      [] ->
        :ok

      gaps ->
        rendered = Enum.map_join(gaps, ", ", fn {name, axis} -> "#{name}/#{axis}" end)

        Logger.info(
          "VendorArtifactCheck: #{length(gaps)} axis(es) have NO machine-readable feed and " <>
            "are checked by nothing: #{rendered}"
        )
    end
  end

  defp check(artifact) do
    {currency_findings, currency_covered} = currency(artifact)
    {advisory_findings, advisory_covered} = advisory(artifact)

    %{
      findings: currency_findings ++ advisory_findings,
      covered: currency_covered ++ advisory_covered
    }
  end

  # ── freshness ──────────────────────────────────────────────────────────────

  defp currency(%{upstream: :none}), do: {[], []}

  defp currency(%{upstream: {:github_releases, repo}} = artifact) do
    scope = scope_key(artifact, "currency")

    case held_finding(artifact, scope) do
      {:held, finding} ->
        {[finding], [scope]}

      :not_held ->
        opts = if track = artifact[:track], do: [track], else: []

        case UpstreamRelease.latest_release(repo, opts) do
          {:ok, tag} ->
            case UpstreamRelease.compare(artifact.declared_version, tag) do
              :behind ->
                {[currency_finding(artifact, scope, tag)], [scope]}

              :incomparable ->
                # Reported, not swallowed. A version we cannot compare is a version
                # we cannot vouch for, and elixir's `1.19.5-otp-28` hits this every
                # run — on the compiler that builds the whole fleet.
                {[incomparable_finding(artifact, scope, tag)], [scope]}

              _current_or_ahead ->
                {[], [scope]}
            end

          {:error, reason} ->
            Logger.warning(
              "VendorArtifactCheck: #{artifact.name} currency lookup failed (#{inspect(reason)}) — " <>
                "holding its finding rather than resolving it"
            )

            {[], []}
        end
    end
  end

  # B-3232: an operator hold is declared data with a review date. Until that
  # date the artifact is "held", not silently current and not stale — the
  # finding names the decision and when it comes back up.
  defp held_finding(artifact, scope) do
    case artifact[:hold] do
      %{reason: reason, review_by: %Date{} = review_by} ->
        if Date.before?(review_by, Date.utc_today()) do
          :not_held
        else
          finding = %Finding{
            rule_module: VendorArtifactStale,
            scope_key: scope,
            severity: :info,
            message: "#{artifact.name} upgrade held by operator decision until #{Date.to_iso8601(review_by)}: #{reason}",
            metadata:
              artifact
              |> base_metadata("currency")
              |> Map.put("hold", %{
                "reason" => reason,
                "review_by" => Date.to_iso8601(review_by)
              })
          }

          {:held, finding}
        end

      _ ->
        :not_held
    end
  end

  defp currency_finding(artifact, scope, tag) do
    %Finding{
      rule_module: VendorArtifactStale,
      scope_key: scope,
      severity: :info,
      message:
        "#{artifact.name} is pinned at #{artifact.declared_version}, upstream is at #{tag}" <>
          if(artifact.in_execution_path?, do: "", else: " (not in the execution path)"),
      metadata: artifact |> base_metadata("currency") |> Map.put("upstream_version", tag)
    }
  end

  defp incomparable_finding(artifact, scope, tag) do
    %Finding{
      rule_module: VendorArtifactStale,
      scope_key: scope,
      severity: :info,
      message:
        "#{artifact.name} pin #{artifact.declared_version} cannot be compared to upstream " <>
          "#{tag} — currency is UNKNOWN, not current",
      metadata:
        artifact
        |> base_metadata("currency")
        |> Map.put("upstream_version", tag)
        |> Map.put("comparison", "incomparable")
    }
  end

  # ── advisories ─────────────────────────────────────────────────────────────

  defp advisory(%{advisories: :none}), do: {[], []}

  defp advisory(%{advisories: {:github_advisories, repo}} = artifact) do
    scope = scope_key(artifact, "advisory")

    case UpstreamRelease.advisories(repo) do
      {:ok, []} ->
        {[], [scope]}

      {:ok, advisories} ->
        waivers = active_waivers()

        case Enum.split_with(
               advisories,
               &(patched?(artifact, &1) or vendor_waived?(waivers, artifact, &1))
             ) do
          {_cleared, []} ->
            {[], [scope]}

          {cleared, open} ->
            # B-3232: a range that does not include our pin is not a finding.
            # Unparseable ranges stay in the finding (fail closed) and are
            # counted explicitly so a human knows what was not decided.
            {affecting, outside} = Enum.split_with(open, &(affects_pin?(artifact, &1) != :out))

            if affecting == [] do
              {[], [scope]}
            else
              unparseable = Enum.count(affecting, &(affects_pin?(artifact, &1) == :unparseable))

              {[
                 advisory_finding(
                   artifact,
                   scope,
                   affecting,
                   cleared,
                   length(outside),
                   unparseable
                 )
               ], [scope]}
            end
        end

      {:error, reason} ->
        Logger.warning(
          "VendorArtifactCheck: #{artifact.name} advisory lookup failed (#{inspect(reason)}) — " <>
            "holding its finding rather than resolving it"
        )

        {[], []}
    end
  end

  defp advisory(%{advisories: {:osv, ecosystem, name}} = artifact) do
    # Declared for completeness; no manifest entry uses it yet. VictoriaLogs was
    # the candidate and returns zero from OSV's Go ecosystem, so GitHub's own
    # advisories are the better source for every current entry.
    Logger.debug("VendorArtifactCheck: OSV source #{ecosystem}/#{name} for #{artifact.name} not yet implemented")

    {[], []}
  end

  # Never parses GitHub's free-text RANGES (">=1.13.0, <= 1.14.3, 1.15.0",
  # erlang's unbounded ">= 22.2") into a verdict — that would be a confident
  # guess on a security question. What it does read is the PATCHED list, which
  # names exact releases upstream shipped: an advisory whose fix is at or below
  # our pin on our own version line is cleared (`UpstreamRelease.patched_for?/2`).
  # Only for artifacts that declare `advisory_package` — the package name whose
  # versions share the pin's line (erlang/otp advisories also list `ssh 5.x`).
  # Anything unparseable, unpatched or ambiguous stays reported, ranges and all,
  # and the operator decides — e.g. firecracker 1.8.0 vs GHSA-776c, whose fixes
  # are 1.14.4/1.15.1 but whose range starts at 1.13.0.
  defp patched?(%{advisory_package: package, declared_version: declared}, advisory) when is_binary(package) do
    patched = Map.get(advisory.patched_by_package || %{}, String.downcase(package), [])
    UpstreamRelease.patched_for?(declared, patched)
  end

  defp patched?(_artifact, _advisory), do: false

  # The operator's half of the comment above: the ranges are read by a human,
  # and a "does not reach our pin" verdict is recorded as an `AdvisoryWaiver`
  # (package = the artifact name, no project) with its reason and review date.
  # A waived advisory is not counted, like a patched one. Fail closed: if the
  # waivers cannot be read, nothing is waived.
  @doc false
  def vendor_waived?(waivers, artifact, advisory) do
    is_binary(advisory.ghsa_id) and
      AdvisoryWaiver.waived?(waivers, artifact.name, advisory.ghsa_id, nil)
  end

  defp active_waivers do
    case AdvisoryWaiver.active(authorize?: false) do
      {:ok, waivers} -> waivers
      _ -> []
    end
  rescue
    _ -> []
  end

  # B-3232: ranges are parsed mechanically for the pin's own version line;
  # an unparseable range is NOT a clean bill of health.
  defp affects_pin?(%{declared_version: version}, advisory) do
    OpsCenter.Security.VersionRange.check(version, Map.get(advisory, :vulnerable_ranges))
  end

  defp advisory_finding(artifact, scope, advisories, cleared, outside_count, unparseable_count) do
    worst = worst_severity(advisories)
    ids = advisories |> Enum.map(& &1.ghsa_id) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    %Finding{
      rule_module: VendorArtifactStale,
      scope_key: scope,
      severity: advisory_severity(artifact, advisories),
      message:
        "#{artifact.name} #{artifact.declared_version}: upstream publishes " <>
          "#{length(advisories)} advisory(ies) (worst: #{worst}) — " <>
          "check the affected ranges against what we run" <>
          cleared_note(cleared) <>
          if(artifact.in_execution_path?, do: "", else: " (not in the execution path)"),
      metadata:
        artifact
        |> base_metadata("advisory")
        |> Map.put("advisory_ids", ids)
        |> Map.put("worst_severity", worst)
        |> Map.put("cleared_by_patched_release", Enum.map(cleared, & &1.ghsa_id))
        |> Map.put("outside_declared_version", outside_count)
        |> Map.put("range_unparseable", unparseable_count)
        |> Map.put(
          "advisories",
          Enum.map(advisories, fn a ->
            %{
              "id" => a.ghsa_id,
              "severity" => a.severity,
              "summary" => a.summary,
              "url" => a.url,
              "vulnerable_ranges" => a.vulnerable_ranges,
              "patched_versions" => a.patched_versions
            }
          end)
        )
    }
  end

  defp cleared_note([]), do: ""

  defp cleared_note(cleared), do: " (#{length(cleared)} more are fixed at or below our pin, or waived, and not counted)"

  @doc """
  The alert severity of an advisory finding (pure; B-101).

  It used to be `:info` always, from the time the finding listed everything
  upstream had published. What reaches a finding now is unpatched at the pin,
  not waived, and either inside its parsed range or unparseable — so it
  carries the advisory's rating, as `DependencyFreshnessCheck` (B-1432) and
  `HostPackageScan` do. Severity drives display and ordering; the rule's tier
  (`:notify`) decides paging, so a truthful rating wakes nobody.

    * not in the execution path → `:info` (installed, no callers);
    * worst CONFIRMED advisory (pin inside its range): critical → `:critical`,
      low → `:info`, anything else or unrated → `:warning`;
    * an unparseable range is undecided: at least `:warning`, never
      `:critical` on its own.
  """
  @spec advisory_severity(map(), [map()]) :: :critical | :warning | :info
  def advisory_severity(%{in_execution_path?: false}, _advisories), do: :info

  def advisory_severity(artifact, advisories) do
    {confirmed, undecided} = Enum.split_with(advisories, &(affects_pin?(artifact, &1) == :in))

    rated =
      case confirmed do
        [] -> :info
        _ -> confirmed |> worst_severity() |> alert_severity()
      end

    if undecided != [] and rated == :info, do: :warning, else: rated
  end

  defp alert_severity("critical"), do: :critical
  defp alert_severity("low"), do: :info
  defp alert_severity(_other), do: :warning

  @severity_order %{"critical" => 4, "high" => 3, "medium" => 2, "low" => 1}

  defp worst_severity(advisories) do
    advisories
    |> Enum.map(&(&1.severity || "unknown"))
    |> Enum.max_by(&Map.get(@severity_order, &1, 0), fn -> "unknown" end)
  end

  # ── plumbing ───────────────────────────────────────────────────────────────

  defp scope_key(artifact, axis), do: "vendor/#{artifact.name}/#{axis}"

  defp base_metadata(artifact, axis) do
    %{
      "artifact" => artifact.name,
      "axis" => axis,
      "declared_version" => artifact.declared_version,
      "ansible_var" => artifact.ansible_var,
      "in_execution_path" => artifact.in_execution_path?,
      "note" => artifact.note
    }
  end

  defp resolve_fixed(covered, findings) do
    if MapSet.size(covered) == 0 do
      Logger.warning("VendorArtifactCheck: nothing covered this run — resolving nothing")
      :ok
    else
      stale = stale_alerts(open_alerts(), covered, findings)

      Enum.each(stale, fn key ->
        Logger.info("VendorArtifactCheck: resolving #{key} — the gap has closed")
      end)

      Monitoring.resolve_scoped(VendorArtifactStale, stale)
    end
  end

  @doc """
  Active vendor findings this run has shown to be resolved.

  Pure and public for the same reason as `HostPackageScan.stale_alerts/3`: the
  branches that matter are the ones deciding NOT to resolve, and no happy-path
  test reaches them.
  """
  @spec stale_alerts([map()], MapSet.t(), [Finding.t()]) :: [String.t()]
  def stale_alerts(active, covered, findings) do
    still_firing = MapSet.new(findings, & &1.scope_key)

    active
    |> Enum.filter(&ours?(&1, covered))
    |> Enum.reject(&MapSet.member?(still_firing, &1.service_name))
    |> Enum.map(& &1.service_name)
  end

  # Ours only when this run actually covered that exact scope — an axis whose
  # upstream we could not reach is UNKNOWN, not clean, and must keep its finding.
  defp ours?(%{alert_type: :vendor_artifact_stale, service_name: name}, covered) do
    MapSet.member?(covered, name)
  end

  defp ours?(_alert, _covered), do: false

  # Active AND acknowledged (B-1538's `:open`). Reading only `:active` meant a
  # muted alert could never be resolved by this sweep, even once the advisory
  # was gone or waived: 2026-10-21 the cloak/braces waivers closed nothing,
  # because every one of those alerts was under a weekly ack.
  @doc false
  def open_alerts do
    case Alert.open(authorize?: false) do
      {:ok, alerts} -> alerts
      _ -> []
    end
  end
end

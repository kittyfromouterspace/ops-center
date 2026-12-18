defmodule OpsCenter.Security.OsvDistro do
  @moduledoc """
  B-2711 / B-2728: host advisories from OSV.dev for every supported distro.

  One client, one advisory shape, one classifier: the distro only changes the
  OSV ecosystem queried and which `affected` entry belongs to the host.

  | distro | ecosystem       | operator-facing id | notes                                  |
  |--------|-----------------|--------------------|----------------------------------------|
  | ubuntu | `Ubuntu:26.04`  | `USN-*`            | keyed on VERSION_ID, never codename (B-1477); Pro/ESM entries flagged |
  | debian | `Debian:13`     | `DSA-*` / `DLA-*`  | keyed on the major release             |

  The history and the reasoning behind the actionable/exposure split live in
  `OpsCenter.Security.OsvUbuntu`, which is now a thin wrapper over this module.

  Releases are the normalised maps `OpsCenter.Security.OsRelease` produces:
  `%{"name" => "debian" | "ubuntu", "version_id" => ...}`.
  """

  alias OpsCenter.Security.DebianVersion
  alias OpsCenter.Security.OsRelease

  @osv_api "https://api.osv.dev/v1"
  @batch_size 1000
  @req_timeout 60_000

  @typedoc """
  One actionable advisory. Deliberately the same shape `UbuntuOval` produces so
  the two sources are interchangeable at the call site.
  """
  @type advisory :: %{
          usn: String.t(),
          cves: [String.t()],
          severity: String.t() | nil,
          cvss_score: float() | nil,
          cvss_vectors: [String.t()],
          package: String.t(),
          fixed_version: String.t(),
          pocket: :main | :esm_apps,
          url: String.t() | nil
        }

  @typedoc "A vulnerability with no fix published for this release."
  @type exposure :: %{
          id: String.t(),
          package: String.t(),
          installed_version: String.t(),
          cves: [String.t()],
          severity: String.t() | nil
        }

  @doc """
  Advisories affecting `packages` on a normalised `release`. `packages` maps source package name to installed source version,
  exactly as `Fusebox.HostPackages.inventory/0` reports it.

  Returns `{:ok, %{actionable: [advisory], exposure: [exposure]}}` or
  `{:error, reason}`.
  """
  @spec advisories(OsRelease.normalized(), %{String.t() => String.t()}) ::
          {:ok, %{actionable: [advisory()], exposure: [exposure()]}} | {:error, term()}
  def advisories(release, packages) when is_map(release) and is_map(packages) do
    with {:ok, ecosystem} <- ecosystem(release),
         {:ok, hits} <- batch_hits(ecosystem, packages),
         {:ok, records} <- fetch_records(hits) do
      {:ok, classify(release, packages, hits, records)}
    end
  end

  @doc "The OSV ecosystem string queried for `release`."
  @spec ecosystem(OsRelease.normalized()) :: {:ok, String.t()} | {:error, term()}
  def ecosystem(release), do: OsRelease.osv_ecosystem(release)

  # ── phase 1: which packages are affected, and by which advisory ids ─────────
  #
  # One batched call per 1000 packages. A non-200 or transport failure aborts
  # the WHOLE scan rather than returning the hits gathered so far: a partial
  # answer here would look like "these packages are clean" for every chunk that
  # failed, which is the exact confusion this programme exists to prevent.
  defp batch_hits(ecosystem, packages) do
    packages
    |> Enum.sort()
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, acc} ->
      case post_batch(ecosystem, chunk) do
        {:ok, hits} -> {:cont, {:ok, acc ++ hits}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp post_batch(ecosystem, chunk) do
    queries =
      Enum.map(chunk, fn {name, version} ->
        %{package: %{name: name, ecosystem: ecosystem}, version: version}
      end)

    case Req.post("#{@osv_api}/querybatch",
           json: %{queries: queries},
           receive_timeout: @req_timeout,
           retry: :transient,
           max_retries: 2
         ) do
      {:ok, %Req.Response{status: 200, body: %{"results" => results}}} when is_list(results) ->
        # Results come back positionally against the queries that produced them.
        hits =
          chunk
          |> Enum.zip(results)
          |> Enum.flat_map(fn {{name, _version}, result} ->
            for %{"id" => id} <- Map.get(result, "vulns") || [], do: {name, id}
          end)

        {:ok, hits}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:osv_batch_http, status}}

      {:error, reason} ->
        {:error, {:osv_batch, reason}}
    end
  end

  # ── phase 2: fetch each DISTINCT advisory once ─────────────────────────────
  #
  # One advisory commonly affects several packages, and the same record is
  # returned under both its UBUNTU-CVE and USN ids, so deduplicating here is
  # what keeps this affordable.
  defp fetch_records(hits) do
    hits
    |> Enum.map(fn {_pkg, id} -> id end)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, acc} ->
      case fetch_one(id) do
        {:ok, rec} -> {:cont, {:ok, Map.put(acc, id, rec)}}
        {:error, reason} -> {:halt, {:error, {:osv_vuln, id, reason}}}
      end
    end)
  end

  defp fetch_one(id) do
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

  # ── classification ─────────────────────────────────────────────────────────

  @doc """
  Split hits into the patch queue and the no-fix-available tail.

  Pure and public because this is the decision that matters: everything about
  whether a host is reported vulnerable, and whether an operator is handed 1
  finding or 87, is decided here.
  """
  @spec classify(
          OsRelease.normalized(),
          %{String.t() => String.t()},
          [{String.t(), String.t()}],
          map()
        ) ::
          %{actionable: [advisory()], exposure: [exposure()]}
  def classify(release, packages, hits, records) do
    {actionable, exposure} =
      hits
      |> Enum.uniq()
      |> Enum.reduce({[], []}, fn {package, id}, {act, exp} ->
        record = Map.get(records, id)
        installed = Map.get(packages, package)

        case affected_entry(record, package, release) do
          nil ->
            {act, exp}

          entry ->
            case fixed_version(entry) do
              # A fix exists. The DebianVersion gate is deliberate belt-and-braces:
              # OSV matched on its enumerated `versions` set, and we independently
              # confirm the ordering before telling an operator to patch.
              fixed when is_binary(fixed) ->
                if is_binary(installed) and DebianVersion.older?(installed, fixed) do
                  {[build_advisory(record, entry, package, fixed) | act], exp}
                else
                  {act, exp}
                end

              nil ->
                {act, [build_exposure(record, package, installed) | exp]}
            end
        end
      end)

    %{actionable: Enum.reverse(actionable), exposure: Enum.reverse(exposure)}
  end

  # The record lists every release it touches. Pick the entry for THIS package on
  # THIS release — `Ubuntu:26.04:LTS` and `Ubuntu:Pro:26.04:LTS` both match, and
  # the Pro one is what carries the ESM fix. Debian's ecosystem is exact
  # (`Debian:13`), so it is matched exactly rather than by substring.
  defp affected_entry(%{"affected" => affected}, package, release) when is_list(affected) do
    affected
    |> Enum.filter(fn a ->
      p = Map.get(a, "package") || %{}
      Map.get(p, "name") == package and ecosystem_matches?(Map.get(p, "ecosystem") || "", release)
    end)
    # Prefer an entry that actually names a fix over one that does not, so a
    # release fixed only in ESM is reported as fixable rather than as exposure.
    |> Enum.sort_by(&(fixed_version(&1) == nil))
    |> List.first()
  end

  defp affected_entry(_record, _package, _release), do: nil

  defp ecosystem_matches?(eco, %{"name" => "ubuntu", "version_id" => v}) when is_binary(v) do
    parts = String.split(eco, ":")
    hd(parts) == "Ubuntu" and v in parts
  end

  defp ecosystem_matches?(eco, %{"name" => "debian"} = release) do
    case ecosystem(release) do
      {:ok, wanted} -> eco == wanted
      _ -> false
    end
  end

  defp ecosystem_matches?(_eco, _release), do: false

  defp fixed_version(entry) do
    entry
    |> Map.get("ranges", [])
    |> Enum.flat_map(&(Map.get(&1, "events") || []))
    |> Enum.find_value(fn ev -> Map.get(ev, "fixed") end)
  end

  defp build_advisory(record, entry, package, fixed) do
    %{
      usn: preferred_id(record),
      cves: cves(record),
      severity: ubuntu_priority(record),
      cvss_score: nil,
      cvss_vectors: cvss_vectors(record),
      package: package,
      fixed_version: fixed,
      pocket: pocket(entry),
      url: advisory_url(record)
    }
  end

  defp build_exposure(record, package, installed) do
    %{
      id: Map.get(record, "id"),
      package: package,
      installed_version: installed,
      cves: cves(record),
      severity: ubuntu_priority(record)
    }
  end

  # A USN is the operator-facing identifier — it is what `pro fix` takes and what
  # the runbook tells someone to look up. Canonical's OSV carries them in
  # `related` on the CVE-namespaced record; prefer one, fall back to the id.
  defp preferred_id(record) do
    related = Map.get(record, "related") || []
    id = Map.get(record, "id")

    cond do
      notice?(id) -> id
      notice = Enum.find(related, &notice?/1) -> notice
      true -> id
    end
  end

  # The operator-facing notice id per distro: USN (Ubuntu), DSA/DLA (Debian).
  defp notice?(id) when is_binary(id),
    do: String.starts_with?(id, "USN-") or String.starts_with?(id, "DSA-") or String.starts_with?(id, "DLA-")

  defp notice?(_), do: false

  defp cves(record) do
    ((Map.get(record, "upstream") || []) ++ (Map.get(record, "aliases") || []))
    |> Enum.filter(&String.starts_with?(&1, "CVE-"))
    |> Enum.uniq()
  end

  defp ubuntu_priority(record) do
    Enum.find_value(Map.get(record, "severity") || [], fn s ->
      if Map.get(s, "type") == "Ubuntu", do: Map.get(s, "score")
    end)
  end

  defp cvss_vectors(record) do
    (Map.get(record, "severity") || [])
    |> Enum.filter(&String.starts_with?(Map.get(&1, "type") || "", "CVSS"))
    |> Enum.map(&Map.get(&1, "score"))
    |> Enum.filter(&is_binary/1)
  end

  # Either signal is sufficient: the Pro-namespaced ecosystem, or Canonical's
  # explicit availability note on the affected entry.
  defp pocket(entry) do
    ecosystem = get_in(entry, ["package", "ecosystem"]) || ""
    availability = get_in(entry, ["ecosystem_specific", "availability"]) || ""

    if String.contains?(ecosystem, "Pro") or String.contains?(availability, "Pro") do
      :esm_apps
    else
      :main
    end
  end

  defp advisory_url(record) do
    Enum.find_value(Map.get(record, "references") || [], fn ref ->
      if Map.get(ref, "type") == "ADVISORY", do: Map.get(ref, "url")
    end)
  end
end

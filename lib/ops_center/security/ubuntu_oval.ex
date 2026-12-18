defmodule OpsCenter.Security.UbuntuOval do
  @moduledoc """
  B-1434: parse Canonical's USN OVAL feed into advisory records.

  ## Why not OSV

  OSV keys Ubuntu advisories by release codename and has NO data for 26.04
  (resolute) — the same openssl returns 47 results under 24.04 and 0 under
  resolute. Pointing the existing `DepPackageChecker` at Ubuntu would therefore
  report a permanently clean fleet with total confidence, which is strictly
  worse than the admitted gap it replaced. Canonical's own OVAL is the
  authoritative source and IS published for resolute:

      https://security-metadata.canonical.com/oval/com.ubuntu.<codename>.usn.oval.xml.bz2

  203 KB compressed, ~5 MB of XML, ~335 definitions.

  ## What a definition looks like

  Each `class="patch"` definition is one USN. The package and the version that
  fixes it are not attributes — they are prose inside the criterion comment:

      <criterion test_ref="..." comment="libssh source package in resolute,
        is affected and has been fixed (note: '0.11.3-1ubuntu2')." />

  so the comment is what has to be parsed. Four shapes appear in the resolute
  feed; the counts below are from the real file on 2026-09-08:

      289  <pkg> source package in resolute, ... (note: '<ver>')
       50  <pkg> source package in esm-apps/resolute, ... (note: '<ver>')
       58  '<ver>' kernel in resolute was vulnerable but has been fixed ...
       58  Is kernel '<ver>' running?

  ## SOURCE packages, not binary packages

  The name in a criterion is the SOURCE package. `dpkg -l` lists BINARY
  packages, and one source builds many binaries (libssh -> libssh-4,
  libssh-dev). Matching binary names against this feed would silently miss
  almost everything, so the host inventory must report `${source:Package}`.

  ## Deliberately not covered yet

  Kernel criteria are keyed on the RUNNING kernel version rather than a source
  package, so they need `uname -r` and a different comparison. They are counted
  and reported by `parse/1` rather than dropped, because "we did not check the
  kernel" and "the kernel is clean" must not look alike.
  """

  @typedoc """
  One advisory against one source package.

  `pocket` is `:main` for the ordinary archive and `:esm_apps` for advisories
  whose fix ships only via Ubuntu Pro — a distinction that changes the
  remediation, since `apt upgrade` alone will not install an ESM fix.
  """
  @type advisory :: %{
          usn: String.t(),
          cves: [String.t()],
          title: String.t(),
          severity: String.t() | nil,
          cvss_score: float() | nil,
          package: String.t(),
          fixed_version: String.t(),
          pocket: :main | :esm_apps,
          url: String.t() | nil
        }

  @doc """
  Parse USN OVAL XML.

  Returns `{:ok, %{advisories: [...], kernel_skipped: n, definitions: n}}`, or
  `{:error, reason}` when the payload is not parseable at all.

  The counts are part of the contract, not decoration: a caller must be able to
  tell "this release genuinely has no advisories" from "the parser understood
  nothing", because those two look identical if you only return a list.
  """
  @spec parse(binary()) :: {:ok, map()} | {:error, term()}
  def parse(xml) when is_binary(xml) do
    if String.contains?(xml, "<oval_definitions") do
      definitions = ~r|<definition\b.*?</definition>|s |> Regex.scan(xml) |> Enum.map(&hd/1)

      {advisories, kernel} =
        Enum.reduce(definitions, {[], 0}, fn defn, {acc, kern} ->
          case parse_definition(defn) do
            {:ok, entries} -> {entries ++ acc, kern}
            {:skip, :kernel} -> {acc, kern + 1}
            :skip -> {acc, kern}
          end
        end)

      {:ok,
       %{
         advisories: Enum.reverse(advisories),
         kernel_skipped: kernel,
         definitions: length(definitions)
       }}
    else
      {:error, :not_oval}
    end
  end

  def parse(_other), do: {:error, :not_binary}

  defp parse_definition(defn) do
    cond do
      not String.contains?(defn, ~s(class="patch")) -> :skip
      kernel_definition?(defn) -> {:skip, :kernel}
      true -> {:ok, package_advisories(defn)}
    end
  end

  # A kernel USN carries no "source package" criterion — only the two kernel
  # shapes. Detecting it by the ABSENCE of a package criterion (rather than by
  # matching on the word "kernel") means a USN that fixes BOTH a kernel and a
  # normal package still contributes its package half.
  defp kernel_definition?(defn), do: package_criteria(defn) == []

  defp package_advisories(defn) do
    usn = attr(defn, ~r|<reference source="USN" ref_id="([^"]+)"|)
    url = attr(defn, ~r|<reference source="USN" ref_id="[^"]+" ref_url="([^"]+)"|)
    title = defn |> attr(~r|<title>(.*?)</title>|s) |> unescape()
    severity = attr(defn, ~r|<severity>([^<]+)</severity>|)

    cves =
      ~r|<reference source="CVE" ref_id="([^"]+)"|
      |> Regex.scan(defn)
      |> Enum.map(&Enum.at(&1, 1))
      |> Enum.uniq()

    # Several <cve> elements may appear with different scores; the worst is the
    # one that should drive severity, so take the maximum rather than the first.
    cvss_score =
      ~r|cvss_score="([0-9.]+)"|
      |> Regex.scan(defn)
      |> Enum.map(&Enum.at(&1, 1))
      |> Enum.map(&parse_float/1)
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> nil
        scores -> Enum.max(scores)
      end

    Enum.map(package_criteria(defn), fn {package, fixed_version, pocket} ->
      %{
        usn: usn,
        cves: cves,
        title: title,
        severity: severity,
        cvss_score: cvss_score,
        package: package,
        fixed_version: fixed_version,
        pocket: pocket,
        url: url
      }
    end)
  end

  # `<pkg> source package in [<pocket>/]<codename>, is affected and has been
  # fixed (note: '<version>').`
  defp package_criteria(defn) do
    ~r|comment="([a-z0-9][a-z0-9.+\-]*) source package in ([a-z0-9\-]+/)?[a-z]+, is affected and has been fixed \(note: '([^']+)'\)|
    |> Regex.scan(defn)
    |> Enum.map(fn [_, package, pocket, version] ->
      {package, version, pocket(pocket)}
    end)
  end

  defp pocket("esm-apps/"), do: :esm_apps
  defp pocket("esm-infra/"), do: :esm_apps
  defp pocket(_), do: :main

  defp attr(text, regex) do
    case Regex.run(regex, text) do
      [_, value] -> String.trim(value)
      _ -> nil
    end
  end

  defp parse_float(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp unescape(nil), do: nil

  defp unescape(s) do
    s
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
  end
end

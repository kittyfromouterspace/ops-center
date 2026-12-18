defmodule OpsCenter.Security.UpstreamRelease do
  @moduledoc """
  B-1483: upstream lookups for `VendorArtifacts` — freshness and advisories.

  ## Auth

  Every repo consulted is public, so this runs unauthenticated by default.
  `VendorArtifacts.checkable/0` is ten entries and the job is daily, so a run
  costs ~20 calls against GitHub's 60/hour unauthenticated budget. A token is
  used when `config :ops_center, :github_api_token` is set, which raises the
  budget to 5000/hour; it is deliberately optional rather than required, since
  needing a credential to answer a public question is how a check quietly stops
  running.

  `Infrastructure.GithubClient` is NOT reused here: it is built around per-user
  OAuth tokens for deploy-key management, and a background currency check has
  no user.

  ## Fails closed, like everything else in this programme

  Both functions return `{:error, reason}` rather than an empty result on any
  transport, status or shape failure. An empty advisory list means "upstream
  publishes none"; an error means "we could not ask". The caller must hold
  existing findings on an error and never resolve them — the fence B-1426,
  B-1430 and B-1434 all restate, and the one B-1482 proved is still worth
  restating, because there it was a *consumer* that turned no-data into
  nothing-to-report.

  ## Version comparison

  Upstream tags and our pins do not agree on shape: GitHub says `v1.16.1`, the
  Ansible pin says `1.8.0`, and meilisearch is pinned `v1.12` — two components,
  not valid semver. `compare/2` normalises both sides (strip a leading `v`, pad
  to three components) and returns `:behind`, `:current`, `:ahead` or
  `:incomparable`.

  `:incomparable` is a real answer and is reported as such rather than being
  coerced to `:current`. Elixir's `1.19.5-otp-28` is the case in point: it
  carries a pre-release segment that means something to asdf and nothing to
  semver ordering. Guessing there would produce a confident wrong answer about
  whether the toolchain that builds every release in the fleet is current.
  """

  @api "https://api.github.com"
  @timeout 30_000

  @typedoc "One published repository security advisory."
  @type advisory :: %{
          ghsa_id: String.t(),
          severity: String.t() | nil,
          summary: String.t() | nil,
          url: String.t() | nil,
          vulnerable_ranges: [String.t()],
          patched_versions: [String.t()],
          patched_by_package: %{String.t() => [String.t()]}
        }

  @doc """
  The newest published release tag for `owner/repo`.

  Uses `/releases/latest`, which excludes drafts and pre-releases — upstream's
  own statement of what it considers current, rather than whatever tag sorts
  highest.
  """
  @spec latest_release(String.t()) :: {:ok, String.t()} | {:error, term()}
  def latest_release(repo) when is_binary(repo), do: latest_release(repo, [])

  @doc """
  The newest STABLE release, optionally restricted to a major line.

  B-3232: `/releases/latest` can return a pre-release (Node's `v27.0.0-alpha…`
  did, leaving every 22.x pin permanently "UNKNOWN"), and a project pinned to
  an LTS line is not stale just because a newer major exists. Filtering the
  release list by `draft`/`prerelease` and by the tag shape is mechanical; a
  confident "incomparable" from an alpha was not.
  """
  @spec latest_release(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def latest_release(repo, opts) when is_binary(repo) do
    major = Keyword.get(opts, :major)

    case get("/repos/#{repo}/releases/latest") do
      {:ok, %{"tag_name" => tag} = body} when is_binary(tag) ->
        if stable?(body) and major_match?(tag, major) do
          {:ok, tag}
        else
          first_stable(repo, major)
        end

      {:ok, _other} ->
        first_stable(repo, major)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp stable?(body) do
    tag = Map.get(body, "tag_name", "")

    Map.get(body, "prerelease") != true and Map.get(body, "draft") != true and
      not prerelease_tag?(tag)
  end

  defp prerelease_tag?(tag) when is_binary(tag) do
    Regex.match?(~r/(?i)(alpha|beta|rc\b|pre|preview|nightly|canary|dev)/, tag)
  end

  defp prerelease_tag?(_), do: true

  defp major_match?(_tag, nil), do: true

  defp major_match?(tag, major) when is_integer(major) do
    case Regex.run(~r/^v?(\d+)/, to_string(tag)) do
      [_, digits] -> String.to_integer(digits) == major
      _ -> false
    end
  end

  defp first_stable(repo, major) do
    case get("/repos/#{repo}/releases?per_page=100") do
      {:ok, list} when is_list(list) ->
        case Enum.find(list, &(stable?(&1) and major_match?(&1["tag_name"], major))) do
          %{"tag_name" => tag} when is_binary(tag) -> {:ok, tag}
          _ -> {:error, :no_stable_release}
        end

      {:ok, _other} ->
        {:error, {:unexpected_shape, repo}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Published security advisories for `owner/repo`.

  `{:ok, []}` means upstream publishes none — a real answer, and the one
  VictoriaLogs gives. It is NOT the same as `{:error, _}`.
  """
  @spec advisories(String.t()) :: {:ok, [advisory()]} | {:error, term()}
  def advisories(repo) when is_binary(repo) do
    case get("/repos/#{repo}/security-advisories") do
      {:ok, list} when is_list(list) -> {:ok, Enum.map(list, &parse_advisory/1)}
      {:ok, _other} -> {:error, {:unexpected_shape, repo}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_advisory(%{} = a) do
    vulns = Map.get(a, "vulnerabilities") || []

    %{
      ghsa_id: Map.get(a, "ghsa_id"),
      severity: Map.get(a, "severity"),
      summary: Map.get(a, "summary"),
      url: Map.get(a, "html_url"),
      vulnerable_ranges: collect(vulns, "vulnerable_version_range"),
      patched_versions: collect(vulns, "patched_versions"),
      patched_by_package: patched_by_package(vulns)
    }
  end

  # One advisory can name several packages — an erlang/otp advisory lists the
  # OTP release AND the application inside it (`ssh 5.5.2`), on unrelated
  # version lines. Keyed by lowercased package name so a caller can pick the
  # one that shares its pin's version line and ignore the rest.
  defp patched_by_package(vulns) do
    vulns
    |> Enum.flat_map(fn v ->
      name = get_in(v, ["package", "name"])
      patched = Map.get(v, "patched_versions")

      if is_binary(name) and is_binary(patched) and String.trim(patched) != "",
        do: [{String.downcase(name), String.trim(patched)}],
        else: []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp collect(vulns, key) do
    vulns
    |> Enum.map(&Map.get(&1, key))
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp get(path) do
    headers =
      [{"accept", "application/vnd.github+json"}, {"user-agent", "ops-center-vendor-check"}] ++
        auth_header()

    case Req.get("#{@api}#{path}",
           headers: headers,
           receive_timeout: @timeout,
           retry: :transient,
           max_retries: 2
         ) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, body}

      # A repo with no advisories and one that has never published a release
      # both 404 here. Distinguished by the caller, not flattened to an error:
      # "upstream publishes nothing" is information.
      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: 403, headers: headers}} ->
        {:error, {:rate_limited, rate_limit_reset(headers)}}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rate_limit_reset(headers) do
    case Map.get(Map.new(headers), "x-ratelimit-reset") do
      [v | _] -> v
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp auth_header do
    case Application.get_env(:ops_center, :github_api_token) do
      token when is_binary(token) and token != "" -> [{"authorization", "Bearer " <> token}]
      _ -> []
    end
  end

  @doc """
  Compare an installed version against an upstream tag.

  Returns `:behind`, `:current`, `:ahead`, or `:incomparable` when either side
  cannot be read as a version. Pure; public for testing.
  """
  @spec compare(String.t(), String.t()) :: :behind | :current | :ahead | :incomparable
  def compare(installed, upstream) when is_binary(installed) and is_binary(upstream) do
    with {:ok, a} <- parse_version(installed),
         {:ok, b} <- parse_version(upstream) do
      case Version.compare(a, b) do
        :lt -> :behind
        :eq -> :current
        :gt -> :ahead
      end
    else
      _ -> :incomparable
    end
  end

  def compare(_installed, _upstream), do: :incomparable

  # `v1.16.1` -> 1.16.1; `v1.12` -> 1.12.0; `1.8.0` -> 1.8.0.
  #
  # Two fleet-specific shapes are normalised rather than refused, because both
  # are DETERMINISTIC restatements of a version rather than guesses, and leaving
  # them incomparable meant the two most important artifacts we have — the
  # compiler and the runtime that build and run every release — reported
  # "UNKNOWN" every single day. A permanent unknown is not caution; it is a
  # finding nobody reads.
  #
  #   OTP-29.0.6      -> 29.0.6     erlang/otp tags releases this way.
  #   1.19.5-otp-28   -> 1.19.5     asdf's elixir pin is <version>-otp-<major>;
  #                                 the OTP major is a BUILD TARGET, not part of
  #                                 the Elixir version, and upstream tags the
  #                                 same release plain `v1.19.5`.
  #
  # Everything else containing `-` is still refused. A genuine semver
  # pre-release (`1.0.0-rc1`) sorts BELOW its release and would read as behind
  # on a matching upstream, so guessing there stays wrong.
  @otp_tag ~r/^OTP-(?<v>\d[\d.]*)$/
  @asdf_otp_suffix ~r/^(?<v>\d[\d.]*)-otp-\d+$/

  defp parse_version(raw) do
    trimmed = String.trim(raw)

    normalised =
      cond do
        captures = Regex.named_captures(@otp_tag, trimmed) -> captures["v"]
        captures = Regex.named_captures(@asdf_otp_suffix, trimmed) -> captures["v"]
        true -> String.trim_leading(trimmed, "v")
      end

    if String.contains?(normalised, "-") do
      :error
    else
      normalised
      |> String.split(".")
      |> pad_to_three()
      |> Version.parse()
    end
  end

  defp pad_to_three(parts) do
    parts
    |> Enum.take(3)
    |> then(&(&1 ++ List.duplicate("0", 3 - length(&1))))
    |> Enum.join(".")
  end

  @doc """
  Is `declared` at or past the release upstream names as the fix?

  `patched` is an advisory's `patched_versions` strings for ONE package (e.g.
  `["29.1.1, 28.5.0.7, 27.3.4.18"]`). The free-text vulnerable RANGES are never
  read — they are the unreliable half (erlang/otp writes `>= 22.2` with no upper
  bound on every advisory, which read literally says every OTP ever is affected).
  The patched list is a set of exact releases upstream shipped, which is a fact.

  The rule: find the patched release(s) on the version line nearest ours —
  longest shared leading components — and require `declared` to be at or above
  the highest of them.

    * `28.5.0.7` vs `29.1.1, 28.5.0.7, 27.3.4.18` -> nearest is 28.5.0.7 -> true
    * `28.5.0.7` vs `28.4.3, 27.3.4.11`           -> nearest is 28.4.3   -> true
    * `1.19.6` vs `1.18.5, 1.19.6, 1.20.4`         -> nearest is 1.19.6   -> true
    * `1.19.6` vs `>= 1.20.1`                      -> nearest is 1.20.1   -> false
    * `28.5.0.7` vs `29.0.2, 27.3.4.13`            -> tie, highest 29.0.2 -> false

  The one assumption is that a fix carries forward into later releases on the
  same line (and into later majors when no nearer line was patched) — how every
  upstream here ships fixes. A tie between lines resolves to the HIGHER one, and
  anything unparseable or empty returns false, so the doubt always lands on
  "still reported". Pure; public for testing.
  """
  @spec patched_for?(String.t(), [String.t()]) :: boolean()
  def patched_for?(declared, patched) when is_binary(declared) and is_list(patched) do
    with {:ok, ours} <- components(declared),
         {:ok, [_ | _] = fixes} <- parse_all(patched) do
      nearest =
        fixes
        |> Enum.group_by(&shared_prefix(&1, ours))
        |> Enum.max_by(&elem(&1, 0))
        |> elem(1)
        |> Enum.max(&(cmp_components(&1, &2) != :lt))

      cmp_components(ours, nearest) != :lt
    else
      _ -> false
    end
  end

  def patched_for?(_declared, _patched), do: false

  defp parse_all(strings) do
    strings
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case raw |> String.trim_leading(">=") |> String.trim() |> components() do
        {:ok, c} -> {:cont, {:ok, [c | acc]}}
        :error -> {:halt, :error}
      end
    end)
  end

  # Full-length integer components — NOT `parse_version/1`, which pads/truncates
  # to three and would read 28.5.0.4 and 28.5.0.7 as the same release.
  defp components(raw) do
    trimmed = String.trim(raw)

    normalised =
      cond do
        captures = Regex.named_captures(@otp_tag, trimmed) -> captures["v"]
        captures = Regex.named_captures(@asdf_otp_suffix, trimmed) -> captures["v"]
        true -> String.trim_leading(trimmed, "v")
      end

    parts = String.split(normalised, ".")

    if Enum.all?(parts, &(&1 =~ ~r/^\d+$/)),
      do: {:ok, Enum.map(parts, &String.to_integer/1)},
      else: :error
  end

  defp shared_prefix(a, b) do
    a |> Enum.zip(b) |> Enum.take_while(fn {x, y} -> x == y end) |> length()
  end

  defp cmp_components(a, b) do
    len = max(length(a), length(b))
    pad = fn l -> l ++ List.duplicate(0, len - length(l)) end

    case {pad.(a), pad.(b)} do
      {x, x} -> :eq
      {x, y} when x < y -> :lt
      _ -> :gt
    end
  end
end

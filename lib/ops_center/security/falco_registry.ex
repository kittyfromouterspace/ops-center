defmodule OpsCenter.Security.FalcoRegistry do
  @moduledoc """
  B-1444: the newest published Falco ruleset version, from the OCI registry.

  Upstream ships the stock ruleset as an OCI artifact
  (`ghcr.io/falcosecurity/rules/falco-rules`), not as a package, so no apt or
  OSV feed can see it. This reads the tag list directly over the standard OCI
  distribution API with an anonymous pull token — no credentials, and no need to
  unmask `falcoctl-artifact-follow`, which stays masked because it hot-swapped
  detection rules on production hosts unattended (B-836/B-873).

  ## Tag filtering is the whole subtlety

  The tag list is not a version list. It carries floating aliases (`latest`,
  `5`, `5.2`), pre-releases (`1.0.0-rc1`) and cosign signature tags
  (`sha256-….sig`). Comparing naively against those would either pick a moving
  target or report a release candidate as the thing to adopt. Only fully
  qualified stable releases — `MAJOR.MINOR.PATCH` — are considered, which drops
  every one of those classes in a single rule.

  ## Fails closed

  Every error path returns `{:error, reason}` and the caller HOLDS: it reports
  nothing and resolves nothing. "Cannot reach ghcr" must never render as "we are
  current" — the same fence as B-1426/B-1430, and the one B-1439 proved still
  matters when a bzip2-into-XML-parser bug surfaced as a warning rather than a
  permanent silent all-clear.
  """

  @registry "https://ghcr.io"
  @repository "falcosecurity/rules/falco-rules"
  @timeout 30_000

  @stable_version ~r/^\d+\.\d+\.\d+$/

  @doc """
  Newest stable ruleset version published upstream, e.g. `{:ok, "5.2.0"}`.
  """
  @spec latest_rules_version() :: {:ok, String.t()} | {:error, term()}
  def latest_rules_version do
    with {:ok, token} <- pull_token(),
         {:ok, tags} <- tags(token) do
      case newest(tags) do
        nil -> {:error, {:no_stable_tags, length(tags)}}
        version -> {:ok, version}
      end
    end
  end

  @doc """
  Newest `MAJOR.MINOR.PATCH` tag, or nil. Pure, so the filtering that actually
  decides what we compare against is testable without a network.
  """
  @spec newest([String.t()]) :: String.t() | nil
  def newest(tags) when is_list(tags) do
    tags
    |> Enum.filter(&Regex.match?(@stable_version, &1))
    |> Enum.sort({:desc, Version})
    |> List.first()
  end

  @doc """
  Is `installed` behind `latest`? Unparseable input is NOT behind — an unknown
  version must never be reported as stale on a guess.
  """
  @spec behind?(String.t() | nil, String.t()) :: boolean()
  def behind?(installed, latest) when is_binary(installed) and is_binary(latest) do
    case {Version.parse(installed), Version.parse(latest)} do
      {{:ok, a}, {:ok, b}} -> Version.compare(a, b) == :lt
      _ -> false
    end
  end

  def behind?(_installed, _latest), do: false

  defp pull_token do
    url = "#{@registry}/token?scope=repository:#{@repository}:pull&service=ghcr.io"

    case Req.get(url, receive_timeout: @timeout) do
      {:ok, %{status: 200, body: %{"token" => token}}} when is_binary(token) -> {:ok, token}
      {:ok, %{status: status}} -> {:error, {:token_status, status}}
      {:error, reason} -> {:error, {:token_failed, reason}}
    end
  end

  defp tags(token) do
    url = "#{@registry}/v2/#{@repository}/tags/list"

    case Req.get(url, auth: {:bearer, token}, receive_timeout: @timeout) do
      {:ok, %{status: 200, body: %{"tags" => tags}}} when is_list(tags) -> {:ok, tags}
      {:ok, %{status: status}} -> {:error, {:tags_status, status}}
      {:error, reason} -> {:error, {:tags_failed, reason}}
    end
  end
end

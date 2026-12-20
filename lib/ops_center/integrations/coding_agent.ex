defmodule OpsCenter.Integrations.CodingAgent do
  @moduledoc """
  Optional HTTP client for an external coding-agent service: the harness that
  runs agent coding sessions and exposes approval gates and an activity pulse.
  OpsCenter surfaces those on its approvals and pulse endpoints.

  The integration is **off unless configured**: with no `:coding_agent_url`
  every call returns `{:error, :not_configured}` without touching the network,
  and callers report the feature as unavailable.

  ## Configuration

    * `:coding_agent_url` — base URL of the service (env `CODING_AGENT_URL`).
    * `:coding_agent_token` — dedicated credential OpsCenter presents to the
      service as `Authorization: Bearer …` (env `CODING_AGENT_TOKEN`). The
      caller's own OpsCenter credential is never sent.
    * `:coding_agent_forward_caller_credential` — legacy compatibility only
      (default `false`): additionally forward the caller's credential as
      `X-OpsCenter-Key`, for services that resolve the human by calling back
      into OpsCenter. Forwarding a user credential to another service widens
      its blast radius; enable it only for a service you operate yourself.
    * `:coding_agent_http_opts` — extra `Req` options (tests use a
      `Req.Test` plug here).

  Every call is best-effort: timeouts, 5xx and DNS failures return
  `{:error, term}` and callers degrade.
  """

  require Logger

  @timeout_ms 3_000

  @doc "True when a service URL is configured."
  @spec configured?() :: boolean()
  def configured?, do: base_url() not in [nil, ""]

  @doc "Pending gate cards, oldest first."
  @spec gate_cards(String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def gate_cards(authorization) do
    with_configured(fn ->
      case Req.get("#{base_url()}/api/approvals", options(authorization)) do
        {:ok, %Req.Response{status: 200, body: %{"cards" => cards}}} when is_list(cards) ->
          {:ok, cards}

        other ->
          upstream_error("gate cards", other)
      end
    end)
  end

  @doc "Recently decided gate cards (approved/denied/timed out)."
  @spec gate_history(String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def gate_history(authorization) do
    with_configured(fn ->
      case Req.get("#{base_url()}/api/approvals/history", options(authorization)) do
        {:ok, %Req.Response{status: 200, body: %{"recent" => rows}}} when is_list(rows) ->
          {:ok, rows}

        other ->
          upstream_error("gate history", other)
      end
    end)
  end

  @doc "The activity pulse aggregate (queue, running sessions, outcomes)."
  @spec pulse(String.t() | nil) :: {:ok, map()} | {:error, term()}
  def pulse(authorization) do
    with_configured(fn ->
      case Req.get("#{base_url()}/api/pulse", options(authorization)) do
        {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
          {:ok, body}

        other ->
          upstream_error("pulse", other)
      end
    end)
  end

  @doc """
  Resolve a gate card. `decision` is `"approved"` or `"denied"`. Returns `:ok`
  or `{:error, {:upstream, status}}` (404 = card already gone).

  `actor_email` names the human who decided. The service records it only
  when the request carries core's own credential (B-5057/B-5058).
  """
  @spec resolve_gate(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, term()}
  def resolve_gate(approval_id, decision, authorization, actor_email \\ nil)

  def resolve_gate(approval_id, decision, authorization, actor_email) when decision in ["approved", "denied"] do
    with_configured(fn ->
      body = with_actor(%{decision: decision}, actor_email)
      opts = Keyword.put(options(authorization), :json, body)

      case Req.post("#{base_url()}/api/approvals/#{approval_id}/resolve", opts) do
        {:ok, %Req.Response{status: 200}} -> :ok
        other -> upstream_error("resolve #{approval_id}", other)
      end
    end)
  end

  def resolve_gate(_id, _decision, _auth, _actor), do: {:error, :invalid_decision}

  @doc "Pull requests the service holds for a human merge (B-5057)."
  @spec held_prs() :: {:ok, [map()]} | {:error, term()}
  def held_prs do
    with_configured(fn ->
      case Req.get("#{base_url()}/api/held_prs", options(nil)) do
        {:ok, %Req.Response{status: 200, body: %{"held_prs" => rows}}} when is_list(rows) ->
          {:ok, rows}

        other ->
          upstream_error("held PRs", other)
      end
    end)
  end

  @doc "Merge a held pull request, naming the human who decided."
  @spec merge_held_pr(String.t(), integer() | String.t(), String.t()) :: :ok | {:error, term()}
  def merge_held_pr(project, number, actor_email) do
    with_configured(fn ->
      opts = Keyword.put(options(nil), :json, with_actor(%{}, actor_email))
      path = "/api/held_prs/#{URI.encode_www_form(project)}/#{number}/merge"

      case Req.post(base_url() <> path, opts) do
        {:ok, %Req.Response{status: 200}} -> :ok
        other -> upstream_error("merge #{project}##{number}", other)
      end
    end)
  end

  defp with_actor(body, email) when is_binary(email) and email != "", do: Map.put(body, :actor_email, email)

  defp with_actor(body, _), do: body

  defp with_configured(fun) do
    if configured?(), do: fun.(), else: {:error, :not_configured}
  end

  defp upstream_error(what, {:ok, %Req.Response{status: status, body: body}}) do
    Logger.warning("CodingAgent: #{what} HTTP #{status}: #{inspect(body)}")
    {:error, {:upstream, status}}
  end

  defp upstream_error(_what, {:error, error}), do: {:error, error}

  defp options(authorization) do
    Keyword.merge(
      [headers: headers(authorization), receive_timeout: @timeout_ms, retry: false],
      http_opts()
    )
  end

  defp headers(authorization) do
    service =
      case OpsCenter.Addons.entry("agents") do
        %{token: token} when is_binary(token) and token != "" ->
          [{"authorization", "Bearer " <> token}]

        _ ->
          []
      end

    service ++ legacy_forwarded(authorization)
  end

  defp legacy_forwarded(authorization) do
    if Application.get_env(:ops_center, :coding_agent_forward_caller_credential, false) do
      case authorization do
        "Bearer " <> credential -> [{"x-opscenter-key", credential}]
        credential when is_binary(credential) -> [{"x-opscenter-key", credential}]
        _ -> []
      end
    else
      []
    end
  end

  # B-5059: the registry's `agents` entry, or the CODING_AGENT_URL /
  # CODING_AGENT_TOKEN environment when none is registered.
  defp base_url do
    case OpsCenter.Addons.entry("agents") do
      %{base_url: url} -> url
      nil -> nil
    end
  end

  defp http_opts, do: Application.get_env(:ops_center, :coding_agent_http_opts, [])
end

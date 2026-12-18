defmodule OpsCenterWeb.Plugs.StampApiKeyUsage do
  @moduledoc """
  Records when an API key was last used to authenticate.

  Runs after `AshAuthentication.Strategy.ApiKey.Plug` in the `:mcp` pipeline.
  That plug attaches the matched `ApiKey` record to the authenticated user as
  metadata (`user.__metadata__.api_key`, `using_api_key?: true`). We read it
  here and stamp `last_used_at` so operators can see which keys are live vs
  stale in the fleet API-key view (/security → API Keys).

  Best-effort and non-blocking: the write happens in a detached Task with
  # authz: auth path, no actor yet; touches only the matched key
  `authorize?: false` (no actor exists on the auth path), and is throttled to
  at most once per `@throttle_seconds` per key so a chatty MCP client doesn't
  generate a DB write on every tool call. Any failure is swallowed — usage
  tracking must never break an authenticated request.
  """

  alias OpsCenter.Accounts.ApiKey

  require Logger

  # Don't re-stamp if the key was already marked used within this window.
  @throttle_seconds 60

  def init(opts), do: opts

  def call(conn, _opts) do
    case conn.assigns[:current_user] do
      %{__metadata__: %{using_api_key?: true, api_key: %ApiKey{} = api_key}} ->
        maybe_stamp(api_key)
        conn

      _ ->
        conn
    end
  end

  defp maybe_stamp(%ApiKey{} = api_key) do
    if stale?(api_key.last_used_at) do
      Task.Supervisor.start_child(OpsCenter.TaskSupervisor, fn ->
        try do
          # authz: auth path, no actor yet; touches only the matched key
          ApiKey.touch_last_used(api_key, authorize?: false)
        rescue
          e -> Logger.warning("Failed to stamp api_key last_used_at: #{Exception.message(e)}")
        end
      end)
    end

    :ok
  end

  defp stale?(nil), do: true

  defp stale?(%DateTime{} = last_used_at) do
    DateTime.diff(DateTime.utc_now(), last_used_at, :second) >= @throttle_seconds
  end
end

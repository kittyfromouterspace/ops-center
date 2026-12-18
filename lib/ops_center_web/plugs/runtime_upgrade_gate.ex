defmodule OpsCenterWeb.Plugs.RuntimeUpgradeGate do
  @moduledoc """
  B-1449 (SDK-01a): gate the `/runtime-upgrade` hot-code-replacement endpoint OFF
  by default.

  The endpoint performs in-place code replacement on the running BEAM under a
  bearer credential, independently of `ProjectIntent`, artifact identity, swap
  safety gates and operator audit — and production env files for blog,
  app_b and ops_center share one `UPGRADE_AUTH_TOKEN` value
  (PROD-03). With the gate off, every request 404s and logs an audit line; the
  route does not admit to existing.

  Re-enable deliberately, fleet-wide, via the control plane's own env:
  `OPS_CENTER_RUNTIME_ENABLED=true`. There is no per-project emergency
  path: a real
  exception needs its own operator-only capability plus exact artifact identity
  and a durable attempt record, which is the capability-grant work (B-1452),
  not a flag flip. Removal is decided in Stage 4 after a consumer inventory.
  """

  import Plug.Conn

  alias OpsCenter.Runtime.Plug

  require Logger

  def init(opts), do: opts

  def call(conn, _opts) do
    enabled = Application.get_env(:ops_center, :runtime_upgrade_enabled, false)

    if enabled do
      Plug.call(conn, Plug.init([]))
    else
      credential_present? = get_req_header(conn, "authorization") != []

      Logger.warning(
        "RuntimeUpgradeGate: rejected request to disabled /runtime-upgrade path=#{conn.request_path} " <>
          "ip=#{:inet.ntoa(conn.remote_ip)} credential_present=#{credential_present?}"
      )

      conn
      |> put_status(:not_found)
      |> Phoenix.Controller.json(%{error: "Not found"})
      |> halt()
    end
  end
end

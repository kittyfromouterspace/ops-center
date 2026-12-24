defmodule OpsCenterWeb.Plugs.VerifyInternalToken do
  @moduledoc """
  Plug that authenticates internal API requests (dual-read, B-1452).

  Two credentials are accepted:

  * the legacy shared bearer (`INTERNAL_API_TOKEN`, `secure_compare`) —
    every current caller; this path is unchanged. Its revocation is
    operator-gated and follows subject migration.
  * a subject-bound capability grant (`OpsCenter.Domain.CapabilityGrant`)
    presented as a bearer: verified by hash lookup + status/expiry, and
    bound to the request as `conn.assigns[:internal_grant]` BEFORE
    controller code runs. Controllers enforce that the asserted identity
    (project/server/placement) IS the grant's subject.

  Authorization failures are audit-logged with a reason class and the
  caller IP — never the presented material.

  A missing `INTERNAL_API_TOKEN` config still fails closed with 503 —
  except for a verifying grant, which is the shape the single-write
  cutover will need when the shared value is removed from config.
  """

  import Plug.Conn

  alias OpsCenter.ControlPlane.CapabilityGrants

  require Logger

  def init(opts), do: opts

  def call(conn, _opts) do
    expected_token = Application.get_env(:ops_center, :internal_api_token)
    configured? = is_binary(expected_token) and expected_token != ""

    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) > 0 ->
        if configured? and shared_bearer?(token, expected_token) do
          shared_bearer(conn)
        else
          verify_grant(conn, token, configured?)
        end

      _ ->
        auth_failure(conn, configured?)
    end
  end

  # During a rotation the previous shared value is accepted too, so hosts
  # (deploy secrets) and guests (env) can switch at different times without a
  # window in which either is refused. Unset it to end the switchover; an
  # unset or empty previous value accepts nothing.
  defp shared_bearer?(token, expected_token) do
    previous = Application.get_env(:ops_center, :internal_api_token_previous)

    Plug.Crypto.secure_compare(token, expected_token) or
      (is_binary(previous) and previous != "" and Plug.Crypto.secure_compare(token, previous))
  end

  # B-39: the shared bearer is being retired. Each use is logged once per
  # (route, caller IP, clock hour), so the remaining callers can be found,
  # and `INTERNAL_API_SHARED_BEARER=refuse` turns it away once that log is
  # quiet. Grants are unaffected.
  defp shared_bearer(conn) do
    if Application.get_env(:ops_center, :internal_api_shared_bearer, "allow") == "refuse" do
      Logger.warning(
        "Internal API request rejected — shared bearer refused route=#{conn.request_path} ip=#{calling_ip(conn)}"
      )

      reject(conn)
    else
      log_shared_bearer_use(conn)
      conn
    end
  end

  @shared_log :ops_center_shared_bearer_log

  defp log_shared_bearer_use(conn) do
    route = route_label(conn)
    ip = calling_ip(conn)
    hour = div(System.system_time(:second), 3600)

    if first_use?({route, ip, hour}) do
      Logger.warning("internal shared bearer used route=#{route} ip=#{ip}")
      # Keep only the current hour's keys, so the table stays small.
      :ets.select_delete(@shared_log, [{{{:_, :_, :"$1"}}, [{:<, :"$1", hour}], [true]}])
    end

    :ok
  rescue
    _ -> :ok
  end

  defp first_use?(key) do
    table =
      case :ets.whereis(@shared_log) do
        :undefined ->
          try do
            :ets.new(@shared_log, [:named_table, :public, :set, read_concurrency: true])
          rescue
            ArgumentError -> @shared_log
          end

        _ ->
          @shared_log
      end

    :ets.insert_new(table, {key})
  end

  # The route pattern, not the raw path: `/deployments/:id/log` is one route.
  defp route_label(conn) do
    case Phoenix.Router.route_info(OpsCenterWeb.Router, conn.method, conn.request_path, conn.host) do
      %{route: route} -> "#{conn.method} #{route}"
      _ -> "#{conn.method} #{conn.request_path}"
    end
  end

  @doc false
  # Tests: forget which shared-bearer uses were already logged.
  def reset_shared_bearer_log do
    if :ets.whereis(@shared_log) != :undefined, do: :ets.delete_all_objects(@shared_log)
    :ok
  end

  defp verify_grant(conn, token, configured?) do
    case CapabilityGrants.verify(token) do
      {:ok, grant} ->
        _ = CapabilityGrants.touch_used(grant, calling_ip(conn))
        assign(conn, :internal_grant, grant)

      {:error, reason} ->
        Logger.warning(
          "Internal API request rejected — grant verification failed reason=#{reason} ip=#{calling_ip(conn)}"
        )

        auth_failure(conn, configured?)
    end
  end

  # No shared-bearer config = the deployment has no internal credential
  # model at all: 503 fail-closed (unchanged). Configured but the presented
  # credential is wrong/missing = the caller's problem: 401.
  defp auth_failure(conn, true), do: reject(conn)
  defp auth_failure(conn, false), do: not_configured(conn)

  defp not_configured(conn) do
    Logger.error("INTERNAL_API_TOKEN is not configured — rejecting internal API request")

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(503, Jason.encode!(%{error: "Internal API not configured"}))
    |> halt()
  end

  defp reject(conn) do
    Logger.warning("Internal API request rejected — invalid or missing token")

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(%{error: "Unauthorized"}))
    |> halt()
  end

  # The peer as RemoteIp resolved it in the endpoint. Never the first
  # X-Forwarded-For entry: the client writes that one itself.
  defp calling_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end

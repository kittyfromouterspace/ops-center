defmodule OpsCenterWeb.Plugs.GrantRouteScope do
  @moduledoc """
  B-3266: a capability grant is only good on the routes made for it.

  `VerifyInternalToken` accepts any verifying grant and binds it as
  `conn.assigns.internal_grant`; before this plug, only the controllers that
  checked that assign (heartbeat, metrics, domains, step timings, ssh-cert,
  the build-worker routes) scoped it. On every other `/api/internal` route a
  blog `runtime_heartbeat` grant worked like the shared bearer: post
  deployment status, report host facts or security events, read any project's
  fleet intent. That never mattered while every tenant VM also held the shared
  bearer, but it is what stands between a compromised tenant and the internal
  API once the bearer is removed from tenant envs.

  This plug runs in the `:internal_api` pipeline after `VerifyInternalToken`.
  It is **default-deny for grants**: a route not listed in `policy/2`
  refuses every grant with 403 (audit-logged with subject, route and IP,
  never token material). The shared bearer carries no grant and passes
  untouched; its own revocation is a separate, operator-gated step.

  Policies:

    * `:self_checked` — the controller (or a plug it declares) already
      enforces grant type, capability and subject; pass it through.
    * `{:grant_types, types}` — any grant of these types.
    * `{:runtime_project, param}` — a `runtime_heartbeat` grant with
      `:heartbeat_write` whose project is the request's `param`, so a
      project can only read or report for itself.
    * `{:host_server, param}` — B-39: a `host_observation` grant whose
      server is the request's `param`, so a host reports only for itself.
  """

  @behaviour Plug

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias OpsCenterWeb.Api

  require Logger

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{assigns: %{internal_grant: grant}} = conn, _opts) when not is_nil(grant) do
    route = route(conn)

    case check(policy(route), grant, conn.params) do
      :ok -> conn
      {:error, reason} -> refuse(conn, grant, route, reason)
    end
  end

  def call(conn, _opts), do: conn

  # Pipeline plugs run before Phoenix records the matched controller/action in
  # `conn.private`, so the route is looked up from the request itself.
  defp route(conn) do
    case Phoenix.Router.route_info(OpsCenterWeb.Router, conn.method, conn.request_path, conn.host) do
      %{plug: controller, plug_opts: action} -> {controller, action}
      _ -> {nil, nil}
    end
  end

  @doc false
  @spec policy({module() | nil, atom() | nil}) :: term()
  # Controllers that enforce the grant themselves.
  def policy({Api.HeartbeatController, :heartbeat}), do: :self_checked
  def policy({Api.MetricsIngestController, :create}), do: :self_checked
  def policy({Api.AnalyticsIngestController, :create}), do: :self_checked
  def policy({Api.CronCheckinController, :create}), do: :self_checked
  def policy({Api.ProjectDomainsController, _}), do: :self_checked
  def policy({Api.StepTimingsController, _}), do: :self_checked
  def policy({Api.InternalController, :ssh_cert}), do: :self_checked
  def policy({Api.GitHubTokenController, :create}), do: :self_checked
  def policy({Api.DevSecretsController, :create}), do: :self_checked
  def policy({Api.BuildQueueController, _}), do: :self_checked
  def policy({Api.DependencyManifestController, _}), do: :self_checked

  def policy({Api.ArtifactController, action}) when action in [:create, :update_status, :present_on], do: :self_checked

  # build_agent authenticates every call with its build-worker grant once
  # BUILD_WORKER=enabled, including the deploy callbacks.
  # B-39: fusebox posts deploy callbacks too, with its host grant.
  def policy({Api.InternalController, action}) when action in [:append_log, :update_status, :push_telemetry],
    do: {:grant_types, [:build_worker, :host_observation]}

  # B-39: a host reports for itself on the routes that name a server.
  def policy({Api.HostFactsController, :host_facts}), do: {:host_server, "server_name"}
  def policy({Api.WatchedUnitsController, :index}), do: {:host_server, "server_name"}
  def policy({Api.InternalController, :network_pool}), do: {:host_server, "server_name"}
  def policy({Api.ArtifactController, :inventory}), do: {:host_server, "host"}

  # B-39: fleet-wide host reports take any host grant.
  def policy({Api.InternalController, action})
      when action in [:push_security_events, :push_probe_results, :push_generic_telemetry, :host_admins],
      do: {:grant_types, [:host_observation]}

  def policy({Api.BackupStatusController, :report}), do: {:grant_types, [:host_observation]}

  # A project reads its own fleet intent and reports its own project nodes
  # (app_a: Fleet.Intent, Ingestion.ProjectNodeReporter).
  def policy({Api.FleetIntentController, :show}), do: {:runtime_project, "slug"}
  def policy({Api.ProjectNodeStatusController, :report}), do: {:runtime_project, "project_slug"}

  # Everything else (the operator's victorialogs lookup, anything added
  # later): shared bearer only.
  def policy(_route), do: :deny

  defp check(:self_checked, _grant, _params), do: :ok

  defp check({:grant_types, types}, grant, _params) do
    if grant.grant_type in types, do: :ok, else: {:error, :grant_type_not_allowed}
  end

  defp check({:runtime_project, param}, grant, params) do
    cond do
      grant.grant_type != :runtime_heartbeat -> {:error, :grant_type_not_allowed}
      :heartbeat_write not in (grant.capabilities || []) -> {:error, :missing_capability}
      grant.slug != params[param] -> {:error, :project_mismatch}
      true -> :ok
    end
  end

  defp check({:host_server, param}, grant, params) do
    cond do
      grant.grant_type != :host_observation ->
        {:error, :grant_type_not_allowed}

      not is_binary(grant.server_name) or grant.server_name != params[param] ->
        {:error, :server_mismatch}

      true ->
        :ok
    end
  end

  defp check(:deny, _grant, _params), do: {:error, :route_not_open_to_grants}

  defp refuse(conn, grant, {controller, action}, reason) do
    Logger.warning(
      "Internal API request rejected — grant not valid for this route " <>
        "subject=#{grant.subject} route=#{inspect(controller)}.#{action} " <>
        "reason=#{reason} ip=#{calling_ip(conn)}"
    )

    conn
    |> put_status(:forbidden)
    |> json(%{error: "grant_not_allowed", reason: to_string(reason)})
    |> halt()
  end

  defp calling_ip(conn) do
    case get_req_header(conn, "x-forwarded-for") do
      [chain | _] -> chain |> String.split(",") |> List.first() |> String.trim()
      _ -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end
end

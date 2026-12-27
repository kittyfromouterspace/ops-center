defmodule OpsCenterWeb.MissionLive do
  @moduledoc """
  Mission workspace — the project-first surface.

  One LiveView per project, addressed by slug. All project-scoped data
  (versions, replicas, config, database, domains, logs, activity, settings)
  lives as tabs inside this workspace. See `docs/ui-implementation-plan.md`.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.AppMetricsComponents, only: [metrics_panel: 1, trends_panel: 1]

  import OpsCenterWeb.Live.AuthHelpers,
    only: [
      require_project_access: 2,
      can_manage_project?: 2,
      can_deploy_project?: 2
    ]

  import OpsCenterWeb.TrafficComponents, only: [traffic_panel: 1]

  alias OpsCenter.Accounts.User
  alias OpsCenter.Agent.ProjectWebhook
  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.DependencySnapshot
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectGitState
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.ProvisioningGate
  alias OpsCenter.MissionProgress
  alias OpsCenter.Projects.RepoAddress
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenter.VictoriaLogs.Client, as: LogsClient
  alias OpsCenterWeb.Components.EnvironmentSwitch

  require Ash.Query
  require Logger

  @sigint_limit 100
  @sigint_refresh 5_000
  @sigint_histogram_buckets 20

  # B-3140: the situational-awareness readout is the default view. The old
  # operational overview is still available as SNAPSHOT so nothing is lost.
  @progress_refresh_ms 120_000

  @tabs [
    {"PROGRESS", :overview},
    {"VERSIONS", :versions},
    {"REPLICAS", :replicas},
    {"CONFIG", :config},
    {"DATABASE", :database},
    {"DOMAINS", :domains},
    {"CRONS", :crons},
    {"PROCESSES", :processes},
    {"TRAFFIC", :traffic},
    {"METRICS", :metrics},
    {"LOGS", :logs},
    {"ACTIVITY", :activity},
    {"PIPELINE", :pipeline},
    {"SNAPSHOT", :snapshot},
    {"SETTINGS", :settings}
  ]

  @valid_tabs Enum.map(@tabs, fn {_, id} -> id end)

  @impl true
  def mount(%{"slug" => slug}, _session, socket) do
    case load_project_by_slug(slug, socket.assigns.current_user) do
      {:ok, project} ->
        case require_project_access(socket, project.id) do
          {:error, socket} ->
            # The redirect is already queued, so @project is deliberately left
            # unset. Mark the socket so no tab loader can ever run against the
            # missing assign and turn the "insufficient clearance" redirect
            # into a crashed LiveView.
            {:ok, assign(socket, :access_denied, true)}

          :ok ->
            if connected?(socket) do
              Broadcaster.subscribe(:replicas)
              Broadcaster.subscribe(:intents)
              Broadcaster.subscribe(:deployments)
              Broadcaster.subscribe(:health, project.id)
              Broadcaster.subscribe(:build_queue)
              Broadcaster.subscribe(:provisioning, project.id)
              # B-3241: re-read the TRAFFIC tab when a rollup pass lands.
              Broadcaster.subscribe(:traffic)
              Process.send_after(self(), :progress_refresh, @progress_refresh_ms)
            end

            can_manage = can_manage_project?(socket, project.id)

            socket =
              socket
              |> assign(:page_title, project.name)
              |> assign(:project, project)
              # B-5260: the TEST | LIVE switch, nil unless part of a pair.
              # B-5261: operators get links to the environments page.
              |> assign(
                :env_setup?,
                OpsCenter.Access.fleet_operator?(socket.assigns.current_user)
              )
              |> then(fn socket ->
                assign(
                  socket,
                  :env_switch,
                  EnvironmentSwitch.build(
                    project,
                    &can_open_project?(socket, &1),
                    socket.assigns.env_setup?
                  )
                )
              end)
              |> assign(:tabs, @tabs)
              |> assign(:active_tab, :overview)
              |> assign(:progress, nil)
              |> assign(:tab_loading, %{})
              |> assign(:tab_load_seq, %{})
              |> assign(:mission_data_loaded, false)
              |> assign(:settings_team_loaded, false)
              |> assign(:can_manage, can_manage)
              |> assign(:can_deploy, can_deploy_project?(socket, project.id))
              |> assign(:current_user, socket.assigns.current_user)
              |> assign(:database, nil)
              |> assign(:database_loaded, false)
              # B-5263: anonymisation coverage (DATABASE, and PIPELINE on test).
              |> assign(:anonymise, nil)
              |> assign(:sigint_logs, [])
              |> assign(:sigint_hits, %{})
              |> assign(:sigint_loading, false)
              |> assign(:sigint_loaded, false)
              |> assign(:sigint_live_tail, false)
              |> assign(:sigint_selected_log, nil)
              |> assign(:sigint_error, nil)
              |> assign(:sigint_filters, %{level: "all", search: "", time_range: "1h"})
              |> assign(:pipeline_loaded, false)
              |> assign(:traffic_report, nil)
              |> assign(:app_metrics, nil)
              |> assign(:app_trends, nil)
              |> assign(:metrics_range, "30d")
              |> assign(:traffic_range, "24h")
              |> assign(:traffic_error, nil)
              |> assign(:pipeline_build_queue, [])
              |> assign(:pipeline_active_build, nil)
              |> assign(:pipeline_errors, [])
              |> assign(:pipeline_errors_loading, false)
              |> assign(:pipeline_errors_error, nil)
              |> assign(:build_agent_logs, [])
              |> assign(:build_agent_loading, false)
              |> assign(:build_agent_show, false)
              |> assign(:show_add_member, false)
              |> assign(:show_edit_config, false)
              |> assign(:all_users, [])
              |> assign(:available_users, [])
              |> assign(:provisioning, false)
              |> assign(:provision_log, [])
              |> assign(:members, [])
              |> assign(:intent, nil)
              |> assign(:drift_count, 0)
              |> assign(:replicas, [])
              |> assign(:replica_rows, [])
              |> assign(:host_agents, [])
              |> assign(:decisions, [])
              |> assign(:current_artifact, nil)
              |> assign(:artifact_view, %{kind: :none, artifact: nil})
              |> assign(:artifacts, [])
              |> assign(:bindings, [])
              |> assign(:deployments, [])
              |> assign(:log_findings, [])
              |> assign(:app_health, nil)
              |> assign(:github_state, nil)
              |> assign(:pending_update, nil)
              |> assign(:dependency_snapshot, nil)
              |> assign(:activity_timeline, [])

            # B-3314: mount no longer blocks on the dashboard and mission-data
            # reads (that was 15+ synchronous queries before first render). The
            # shell paints immediately; the data lands in the background.
            socket =
              if connected?(socket) do
                socket
                |> load_overview_async()
                |> load_mission_data_async()
              else
                socket
              end

            {:ok, socket}
        end

      :error ->
        {:ok,
         socket
         |> put_flash(:error, "MISSION NOT FOUND IN REGISTRY")
         |> push_navigate(to: ~p"/")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # access denied: mount queued the redirect and deliberately never assigned
    # :project. Never run a tab loader against that socket — each one reads
    # socket.assigns.project and would raise KeyError.
    if socket.assigns[:access_denied] do
      {:noreply, socket}
    else
      tab = params_tab(params)
      previous_tab = socket.assigns[:active_tab]

      socket =
        socket
        |> assign(:active_tab, tab)
        |> maybe_load_tab(tab)
        |> refresh_progress_on_return(tab, previous_tab)

      {:noreply, socket}
    end
  end

  # B-3308: the progress readout froze for the rest of the session once the
  # operator visited another tab — the refresh timer only re-armed itself while
  # PROGRESS was showing. Re-arm the timer unconditionally (handle_info/2) and
  # re-read on every return to PROGRESS, so going to LOGS and back shows current
  # numbers instead of whatever was true when the workspace mounted.
  defp refresh_progress_on_return(socket, :overview, previous_tab) when previous_tab not in [nil, :overview] do
    load_overview_async(socket)
  end

  defp refresh_progress_on_return(socket, _tab, _previous_tab), do: socket

  # Lazy-load expensive per-tab data so the initial mount stays fast.
  defp maybe_load_tab(socket, :overview) do
    if connected?(socket) and is_nil(socket.assigns[:progress]) do
      load_overview_async(socket)
    else
      socket
    end
  end

  defp maybe_load_tab(socket, :snapshot), do: socket

  # B-21: the CRONS tab is a LiveComponent that reads its own rows.
  defp maybe_load_tab(socket, :crons), do: socket

  # B-46: the PROCESSES tab is a LiveComponent that reads its own rows.
  defp maybe_load_tab(socket, :processes), do: socket

  defp maybe_load_tab(socket, :database) do
    if connected?(socket) and !socket.assigns.database_loaded do
      project = socket.assigns.project

      socket
      |> tab_load_async(:database, fn -> load_database(project.database_name) end)
      |> load_anonymise_async()
    else
      socket
    end
  end

  defp maybe_load_tab(socket, :logs) do
    if connected?(socket) and !socket.assigns.sigint_loaded do
      socket
      |> assign(sigint_loading: true, sigint_loaded: true)
      |> load_sigint_async()
    else
      socket
    end
  end

  defp maybe_load_tab(socket, :pipeline) do
    if connected?(socket) and !socket.assigns.pipeline_loaded do
      socket
      |> assign(:pipeline_loaded, true)
      |> load_pipeline_queue_async()
      |> assign(:pipeline_errors_loading, true)
      |> load_pipeline_errors_async()
      |> then(&if(&1.assigns.project.environment == :test, do: load_anonymise_async(&1), else: &1))
    else
      socket
    end
  end

  # B-3241: the TRAFFIC tab re-loads on every open and on every rollup
  # broadcast while it is showing. B-3314: the read runs in the background.
  defp maybe_load_tab(socket, :traffic) do
    if connected?(socket) do
      load_traffic_async(socket)
    else
      socket
    end
  end

  # B-3252: private app metrics. This LiveView already enforced project access
  # in mount, which is what keeps business numbers to admins + members.
  defp maybe_load_tab(socket, :metrics) do
    if connected?(socket) do
      load_app_metrics_async(socket)
    else
      socket
    end
  end

  # B-3314: members + the user directory are only needed on SETTINGS, and the
  # all-users read is not free — load them when the tab opens, not on mount.
  defp maybe_load_tab(socket, :settings) do
    if connected?(socket) and !socket.assigns.settings_team_loaded do
      load_settings_team_async(socket)
    else
      socket
    end
  end

  defp maybe_load_tab(socket, _), do: socket

  # ── Async tab loads (B-3314) ─────────────────────────────────────────────
  #
  # Every read in this workspace runs inside Task.Supervisor and lands in
  # handle_info({ref, {:tab_loaded, ...}}). While a load is in flight the
  # LiveView process stays free to answer longpoll polls — the old
  # synchronous loads blocked the process for seconds, the client's longpoll
  # timed out behind them, and the browser showed "crashed liveview" errors
  # without any matching server-side exception.

  # Loads slower than this log a warning naming the tab, so production logs
  # point straight at whichever read is slow today.
  @slow_tab_load_ms 500

  defp tab_load_async(socket, key, fun, opts \\ []) when is_function(fun, 0) do
    loading = socket.assigns[:tab_loading] || %{}

    if loading[key] == true and :dedupe in opts do
      # A load for this tab is already in flight; its result is fresh enough.
      socket
    else
      seq = Map.get(socket.assigns[:tab_load_seq] || %{}, key, 0) + 1

      if tab_loads_inline?() do
        # Test seam (B-3314): the SQL sandbox shares one connection, so
        # concurrent task queries trip over each other. Run the load on this
        # process and deliver the identical tagged message, so handle_info/2
        # and the loading flags are exercised exactly as in production.
        {micros, result} = run_tab_load(fun)
        send(self(), {make_ref(), {:tab_loaded, key, seq, result, micros}})
      else
        Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, fn ->
          {micros, result} = run_tab_load(fun)
          {:tab_loaded, key, seq, result, micros}
        end)
      end

      socket
      |> assign(:tab_loading, Map.put(loading, key, true))
      |> assign(:tab_load_seq, Map.put(socket.assigns[:tab_load_seq] || %{}, key, seq))
    end
  end

  defp run_tab_load(fun) do
    :timer.tc(fn ->
      try do
        {:ok, fun.()}
      rescue
        e -> {:error, Exception.message(e)}
      catch
        kind, reason -> {:error, {kind, reason}}
      end
    end)
  end

  defp tab_loads_inline?, do: Application.get_env(:ops_center, :tab_load_inline, false)

  # The loaders capture plain values, never the socket.
  defp load_overview_async(socket) do
    project = socket.assigns.project
    tab_load_async(socket, :overview, fn -> MissionProgress.dashboard(project) end, dedupe: true)
  end

  defp load_mission_data_async(socket) do
    project = socket.assigns.project
    tab_load_async(socket, :mission_data, fn -> build_mission_data(project) end, dedupe: true)
  end

  defp load_settings_team_async(socket) do
    project_id = socket.assigns.project.id
    can_manage = socket.assigns.can_manage
    tab_load_async(socket, :settings_team, fn -> build_settings_team(project_id, can_manage) end)
  end

  defp load_pipeline_queue_async(socket) do
    project_id = socket.assigns.project.id

    tab_load_async(socket, :pipeline_queue, fn -> read_pipeline_queue(project_id) end, dedupe: true)
  end

  defp load_traffic_async(socket) do
    project = socket.assigns.project
    range = socket.assigns.traffic_range
    tab_load_async(socket, :traffic, fn -> OpsCenter.Traffic.project_report(project, range) end)
  end

  defp load_app_metrics_async(socket) do
    slug = socket.assigns.project.slug
    range = socket.assigns.metrics_range

    tab_load_async(socket, :metrics, fn ->
      {OpsCenter.AppMetrics.latest(slug), OpsCenter.AppMetrics.trends(slug, range)}
    end)
  end

  defp apply_tab_result(socket, :overview, {:ok, dashboard}) do
    assign(socket, :progress, dashboard)
  end

  defp apply_tab_result(socket, :overview, {:error, reason}) do
    Logger.warning("MissionLive overview load failed: #{inspect(reason)}")
    assign(socket, :progress, socket.assigns[:progress] || MissionProgress.empty_dashboard())
  end

  defp apply_tab_result(socket, :mission_data, {:ok, data}) do
    socket |> assign(data) |> assign(:mission_data_loaded, true)
  end

  defp apply_tab_result(socket, :mission_data, {:error, reason}) do
    Logger.warning("MissionLive mission-data load failed: #{inspect(reason)}")
    assign(socket, :mission_data_loaded, true)
  end

  defp apply_tab_result(socket, :settings_team, {:ok, {members, all_users, available_users}}) do
    socket
    |> assign(members: members, all_users: all_users, available_users: available_users)
    |> assign(:settings_team_loaded, true)
  end

  defp apply_tab_result(socket, :settings_team, {:error, reason}) do
    Logger.warning("MissionLive settings team load failed: #{inspect(reason)}")

    socket
    |> assign(members: [], all_users: [], available_users: [])
    |> assign(:settings_team_loaded, true)
  end

  defp apply_tab_result(socket, :pipeline_queue, {:ok, {queue, active_build}}) do
    assign(socket, pipeline_build_queue: queue, pipeline_active_build: active_build)
  end

  defp apply_tab_result(socket, :pipeline_queue, {:error, reason}) do
    Logger.warning("MissionLive pipeline queue load failed: #{inspect(reason)}")
    socket
  end

  defp apply_tab_result(socket, :traffic, {:ok, report}) do
    assign(socket, traffic_report: report, traffic_error: nil)
  end

  defp apply_tab_result(socket, :traffic, {:error, reason}) do
    Logger.warning("MissionLive traffic load failed: #{inspect(reason)}")
    assign(socket, traffic_error: "Traffic could not be read: #{reason}")
  end

  defp apply_tab_result(socket, :metrics, {:ok, {rows, trends}}) do
    assign(socket, app_metrics: rows, app_trends: trends)
  end

  defp apply_tab_result(socket, :metrics, {:error, reason}) do
    Logger.warning("MissionLive app metrics load failed: #{inspect(reason)}")
    assign(socket, app_metrics: [], app_trends: nil)
  end

  defp apply_tab_result(socket, :database, {:ok, database}) do
    socket |> assign(:database, database) |> assign(:database_loaded, true)
  end

  defp apply_tab_result(socket, :database, {:error, reason}) do
    Logger.warning("MissionLive database load failed: #{inspect(reason)}")
    assign(socket, :database_loaded, true)
  end

  defp apply_tab_result(socket, :anonymise, {:ok, result}), do: assign(socket, :anonymise, result)

  defp apply_tab_result(socket, :anonymise, {:error, reason}) do
    Logger.warning("MissionLive anonymise load failed: #{inspect(reason)}")
    socket
  end

  defp apply_tab_result(socket, _key, _result), do: socket

  # B-5263: reads the database schema (column names only), so off-process.
  defp load_anonymise_async(socket) do
    project = socket.assigns.project

    tab_load_async(socket, :anonymise, fn -> OpsCenter.Anonymise.coverage_for(project) end, [
      :dedupe
    ])
  end

  @impl true
  def handle_event("metrics_refresh", _params, socket), do: {:noreply, load_app_metrics_async(socket)}

  def handle_event("metrics_range", %{"range" => range}, socket) do
    range = if range in OpsCenter.AppMetrics.trend_ranges(), do: range, else: "30d"
    {:noreply, socket |> assign(:metrics_range, range) |> load_app_metrics_async()}
  end

  def handle_event("traffic_range", %{"range" => range}, socket) do
    range = if range in OpsCenter.Traffic.ranges(), do: range, else: "24h"
    {:noreply, socket |> assign(:traffic_range, range) |> load_traffic_async()}
  end

  def handle_event("change_tab", %{"tab" => tab}, socket) do
    tab = String.to_existing_atom(tab)

    {:noreply,
     push_patch(socket,
       to: ~p"/missions/#{socket.assigns.project.slug}?tab=#{tab}",
       replace: true
     )}
  end

  # B-3140: the progress readout is a point-in-time view; let the operator
  # re-read it without leaving the mission.
  def handle_event("refresh_progress", _params, socket) do
    {:noreply, load_overview_async(socket)}
  end

  def handle_event("pause_intent", _params, socket) do
    if socket.assigns.can_deploy do
      project = socket.assigns.project

      case ProjectIntent.pause(project.id, actor: socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> load_mission_data_async()
           |> put_flash(:info, "Deploys paused for #{project.name}.")}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "FAILED TO PAUSE — NO INTENT REGISTERED")}
      end
    else
      {:noreply, put_flash(socket, :error, "You need deploy access to this mission for that.")}
    end
  end

  def handle_event("pin_version", %{"hash" => hash}, socket) do
    if socket.assigns.can_deploy do
      pin_intent_to(socket, hash)
    else
      {:noreply, put_flash(socket, :error, "You need deploy access to this mission for that.")}
    end
  end

  def handle_event("promote_latest", _params, socket) do
    if socket.assigns.can_deploy do
      latest_ready = Enum.find(socket.assigns.artifacts, &(&1.status == :ready))

      case latest_ready do
        nil ->
          {:noreply, put_flash(socket, :error, "NO READY ARTIFACT TO PROMOTE")}

        artifact ->
          pin_intent_to(socket, artifact.artifact_hash)
      end
    else
      {:noreply, put_flash(socket, :error, "You need deploy access to this mission for that.")}
    end
  end

  def handle_event("resume_intent", _params, socket) do
    if socket.assigns.can_deploy do
      project = socket.assigns.project

      case ProjectIntent.resume(project.id, actor: socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> load_mission_data_async()
           |> put_flash(:info, "Deploys resumed for #{project.name}.")}

        {:error, error} ->
          {:noreply, put_flash(socket, :error, "Could not resume deploys: #{config_error_message(error)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "You need deploy access to this mission for that.")}
    end
  end

  def handle_event("sigint_filter", params, socket) do
    filters = %{
      level: params["level"] || "all",
      search: params["search"] || "",
      time_range: params["time_range"] || "1h"
    }

    {:noreply,
     socket
     |> assign(sigint_filters: filters, sigint_loading: true, sigint_selected_log: nil)
     |> load_sigint_async()}
  end

  def handle_event("sigint_toggle_tail", _params, socket) do
    new_tail = !socket.assigns.sigint_live_tail

    if new_tail do
      Process.send_after(self(), :sigint_tail_refresh, @sigint_refresh)
    end

    {:noreply, assign(socket, :sigint_live_tail, new_tail)}
  end

  def handle_event("sigint_select_log", %{"idx" => idx_str}, socket) do
    idx = String.to_integer(idx_str)
    log = Enum.at(socket.assigns.sigint_logs, idx)
    selected = if socket.assigns.sigint_selected_log == log, do: nil, else: log
    {:noreply, assign(socket, :sigint_selected_log, selected)}
  end

  def handle_event("sigint_close_detail", _params, socket) do
    {:noreply, assign(socket, :sigint_selected_log, nil)}
  end

  def handle_event("sigint_toggle_build_agent", _params, socket) do
    show = !socket.assigns.build_agent_show

    socket =
      if show && socket.assigns.build_agent_logs == [] do
        socket
        |> assign(build_agent_show: true, build_agent_loading: true)
        |> load_build_agent_async()
      else
        assign(socket, :build_agent_show, show)
      end

    {:noreply, socket}
  end

  def handle_event("reload_pipeline_errors", _params, socket) do
    {:noreply,
     socket
     |> assign(pipeline_errors_loading: true, pipeline_errors_error: nil)
     |> load_pipeline_errors_async()}
  end

  def handle_event("show_add_member", _params, socket) do
    {:noreply, assign(socket, show_add_member: true)}
  end

  def handle_event("cancel_add_member", _params, socket) do
    {:noreply, assign(socket, show_add_member: false)}
  end

  def handle_event("add_member", %{"member" => params}, socket) do
    if socket.assigns.can_manage do
      project = socket.assigns.project
      role = String.to_existing_atom(params["role"])
      whole_group? = params["whole_group"] == "true" && project.mission_group

      flash =
        if whole_group? do
          %{added: added, total: total} =
            OpsCenter.MissionControl.assign_user_to_group(
              project.mission_group,
              params["user_id"],
              role,
              socket.assigns.current_user
            )

          "OPERATOR ASSIGNED TO #{added}/#{total} MISSIONS IN #{String.upcase(project.mission_group)}"
        else
          ProjectMembership.add_member!(
            %{project_id: project.id, user_id: params["user_id"], role: role},
            actor: socket.assigns.current_user
          )

          "OPERATOR ASSIGNED TO MISSION"
        end

      {:noreply,
       socket
       |> load_settings_team_async()
       |> assign(show_add_member: false)
       |> put_flash(:info, flash)}
    else
      {:noreply, put_flash(socket, :error, "You need manage access to this mission for that.")}
    end
  end

  def handle_event("change_member_role", %{"membership_id" => id, "role" => role}, socket) do
    if socket.assigns.can_manage do
      case Enum.find(socket.assigns.members, fn {m, _u} -> m.id == id end) do
        nil ->
          {:noreply, put_flash(socket, :error, "MEMBERSHIP NOT FOUND IN REGISTRY")}

        {membership, _user} ->
          ProjectMembership.update_role(membership, String.to_existing_atom(role), actor: socket.assigns.current_user)

          {:noreply, load_settings_team_async(socket)}
      end
    else
      {:noreply, put_flash(socket, :error, "You need manage access to this mission for that.")}
    end
  end

  def handle_event("remove_member", %{"id" => id}, socket) do
    if socket.assigns.can_manage do
      case Enum.find(socket.assigns.members, fn {m, _u} -> m.id == id end) do
        nil ->
          {:noreply, put_flash(socket, :error, "MEMBERSHIP NOT FOUND IN REGISTRY")}

        {membership, _user} ->
          ProjectMembership.remove_member(membership,
            actor: socket.assigns.current_user
          )

          {:noreply,
           socket
           |> load_settings_team_async()
           |> put_flash(:info, "OPERATOR REMOVED FROM MISSION")}
      end
    else
      {:noreply, put_flash(socket, :error, "You need manage access to this mission for that.")}
    end
  end

  def handle_event("show_edit_config", _params, socket) do
    {:noreply,
     assign(socket,
       show_edit_config: true,
       # Whether one is set, never the URL itself (it is a credential).
       discord_webhook_configured?: ProjectWebhook.configured?(socket.assigns.project)
     )}
  end

  # B-30: a platform admin changes where the project is built from. Review
  # first (old and new, and that saving does not deploy), then confirm; the
  # confirm is a step-up event (fresh TOTP, OpsCenterWeb.StepUp).
  def handle_event("review_repo", %{"source" => source}, socket) do
    %{project: project, current_user: user} = socket.assigns

    with true <- source_editable?(user, project),
         {:ok, repo} <- RepoAddress.validate(source["repo"]),
         {:ok, branch} <- RepoAddress.validate_branch(source["branch"]) do
      if {repo, branch} == {project.repo, project.branch} do
        {:noreply, assign(socket, repo_review: nil, repo_error: "nothing changed")}
      else
        {:noreply, assign(socket, repo_review: %{repo: repo, branch: branch}, repo_error: nil)}
      end
    else
      false -> {:noreply, assign(socket, repo_review: nil, repo_error: nil)}
      {:error, msg} -> {:noreply, assign(socket, repo_review: nil, repo_error: msg)}
    end
  end

  def handle_event("cancel_repo", _params, socket) do
    {:noreply, assign(socket, repo_review: nil, repo_error: nil)}
  end

  def handle_event("confirm_repo", _params, socket) do
    %{project: project, current_user: user} = socket.assigns

    case {source_editable?(user, project), socket.assigns[:repo_review]} do
      {true, %{repo: repo, branch: branch}} ->
        case Ash.update(project, %{repo: repo, branch: branch}, action: :update, actor: user) do
          {:ok, updated} ->
            {:noreply,
             socket
             |> assign(project: updated, repo_review: nil, repo_error: nil)
             |> put_flash(
               :info,
               "Source saved; nothing was deployed. The new repo needs its deploy key and webhook " <>
                 "(GitHub setup), and the old repo's should be removed."
             )}

          {:error, error} ->
            {:noreply, assign(socket, repo_error: "not saved: " <> Exception.message(error))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_config", _params, socket) do
    {:noreply, assign(socket, show_edit_config: false)}
  end

  def handle_event("update_config", %{"config" => params}, socket) do
    if socket.assigns.can_manage do
      case rename_from_form(socket.assigns.project, params["name"], socket.assigns.current_user) do
        {:ok, project} ->
          update_config(project, params, socket)

        {:error, message} ->
          {:noreply, put_flash(socket, :error, "Settings not saved: #{message}")}
      end
    else
      {:noreply, put_flash(socket, :error, "You need manage access to this mission for that.")}
    end
  end

  def handle_event("delete_mission", _params, socket) do
    if socket.assigns.can_manage do
      project = socket.assigns.project

      case Ash.destroy(project, actor: socket.assigns.current_user) do
        :ok ->
          {:noreply,
           socket
           |> put_flash(:info, "#{project.name} is decommissioned.")
           |> push_navigate(to: ~p"/")}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "FAILED TO DECOMMISSION MISSION")}
      end
    else
      {:noreply, put_flash(socket, :error, "You need manage access to this mission for that.")}
    end
  end

  def handle_event("provision", _params, socket) do
    user = socket.assigns.current_user
    infra_admin? = user != nil && user.platform_role == :admin

    cond do
      not infra_admin? ->
        # B-1448: host-privileged operations are an infrastructure-admin
        # boundary — can_deploy (project deploy permission) is the wrong fence.
        ProvisioningGate.refuse!("mission_live",
          user_id: user && user.id,
          reason: "not_infrastructure_admin"
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           "Only an admin can provision a mission."
         )}

      not ProvisioningGate.active?() ->
        ProvisioningGate.refuse!("mission_live",
          user_id: user.id,
          reason: "no_break_glass_window"
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           "Provisioning is closed. An admin opens a time-limited window first (PROVISIONING_BREAK_GLASS_UNTIL on the control plane)."
         )}

      true ->
        project = socket.assigns.project

        %{project_id: project.id}
        |> OpsCenter.Jobs.ProvisionWorker.new()
        |> Oban.insert()

        {:noreply,
         socket
         |> assign(provisioning: true, provision_log: [])
         |> put_flash(:info, "Provisioning started for #{project.name}.")}
    end
  end

  @impl true
  def handle_info({topic, _payload}, socket) when topic in [:replicas, :intents, :deployments] do
    # B-3314: these are fleet-wide topics — every replica heartbeat and every
    # other project's deployment landed here and re-ran nine queries
    # synchronously inside this LiveView. Refresh in the background instead.
    {:noreply, load_mission_data_async(socket)}
  end

  def handle_info({:health, _payload}, socket) do
    {:noreply, load_mission_data_async(socket)}
  end

  def handle_info({:build_queue, %{event: :log, project_id: pid} = payload}, socket) do
    # Log-tail append: only refresh the active build row, not the full queue.
    socket =
      if pid == socket.assigns.project.id do
        update_active_build_log(socket, payload[:build_queue_id])
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:build_queue, payload}, socket) do
    project_id = socket.assigns.project.id

    socket =
      if payload[:project_id] == project_id do
        load_pipeline_queue_async(socket)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:provisioning, %{event: :completed, project_id: project_id}}, socket) do
    # authz: project access checked in mount (require_project_access); data is this project only
    {:ok, project} =
      SafeRead.get(Project, project_id, authorize?: false)

    {:noreply,
     socket
     |> assign(project: project || socket.assigns.project, provisioning: false)
     |> put_flash(:info, "MISSION PROVISIONED SUCCESSFULLY")}
  end

  def handle_info({:provisioning, %{event: :failed, error: error}}, socket) do
    {:noreply,
     socket
     |> assign(provisioning: false)
     |> put_flash(:error, "Provisioning failed: #{error}")}
  end

  def handle_info({:provisioning, %{event: :log_output, data: data}}, socket) do
    {:noreply, assign(socket, provision_log: socket.assigns.provision_log ++ [data])}
  end

  def handle_info({:provisioning, _}, socket), do: {:noreply, socket}

  # B-3314: results from every async tab load land here. `micros` drives the
  # slow-load warning (the identification tool for which read is slow in prod);
  # `seq` drops results from loads that were superseded before they finished.
  def handle_info({ref, {:tab_loaded, key, seq, result, micros}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    ms = div(micros, 1000)

    if ms >= @slow_tab_load_ms do
      Logger.warning("MissionLive slow tab load: #{key} took #{ms}ms")
    else
      Logger.debug("MissionLive tab #{key} loaded in #{ms}ms")
    end

    current_seq = Map.get(socket.assigns[:tab_load_seq] || %{}, key, 0)

    if seq < current_seq do
      {:noreply, socket}
    else
      socket = apply_tab_result(socket, key, result)

      {:noreply, assign(socket, :tab_loading, Map.put(socket.assigns[:tab_loading] || %{}, key, false))}
    end
  end

  def handle_info({ref, {:sigint_logs_result, result}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, logs, _remote_errors} ->
        {:noreply, assign(socket, sigint_logs: logs, sigint_loading: false, sigint_error: nil)}

      {:error, reason} ->
        {:noreply, assign(socket, sigint_loading: false, sigint_error: inspect(reason))}
    end
  end

  def handle_info({ref, {:sigint_hits_result, result}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, hits} -> {:noreply, assign(socket, :sigint_hits, hits)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({ref, {:pipeline_errors_result, result}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, logs, _remote_errors} ->
        {:noreply,
         assign(socket,
           pipeline_errors: logs,
           pipeline_errors_loading: false,
           pipeline_errors_error: nil
         )}

      {:error, reason} ->
        {:noreply, assign(socket, pipeline_errors_loading: false, pipeline_errors_error: inspect(reason))}
    end
  end

  def handle_info({ref, {:build_agent_logs_result, result}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, logs, _remote_errors} ->
        {:noreply,
         assign(socket,
           build_agent_logs: logs,
           build_agent_loading: false
         )}

      _ ->
        {:noreply, assign(socket, build_agent_loading: false)}
    end
  end

  def handle_info(:progress_refresh, socket) do
    # Always re-arm: skipping the send while another tab is showing is what
    # used to stop the refresh for the rest of the session.
    Process.send_after(self(), :progress_refresh, @progress_refresh_ms)

    if socket.assigns.active_tab == :overview do
      {:noreply, load_overview_async(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:sigint_tail_refresh, socket) do
    if socket.assigns.sigint_live_tail and socket.assigns.active_tab == :logs do
      Process.send_after(self(), :sigint_tail_refresh, @sigint_refresh)
      {:noreply, load_sigint_async(socket)}
    else
      {:noreply, assign(socket, sigint_live_tail: false)}
    end
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket) do
    {:noreply, socket}
  end

  def handle_info({:traffic, _payload}, socket) do
    if socket.assigns.active_tab == :traffic,
      do: {:noreply, load_traffic_async(socket)},
      else: {:noreply, socket}
  end

  # Last resort: an unknown broadcast or a late task message must not take the
  # mission workspace down. MissionControlLive and LogsLive already have this
  # clause; MissionLive did not, so any new PubSub topic crashed the LiveView.
  def handle_info(message, socket) do
    Logger.debug("MissionLive ignored message: #{inspect(message, limit: 10)}")
    {:noreply, socket}
  end

  # B-67: the name goes through FleetControl's rename_project (only the name
  # changes, audited, no config hash recompute). Unchanged or absent: no call.
  defp rename_from_form(project, nil, _user), do: {:ok, project}

  defp rename_from_form(project, name, user) do
    if String.trim(name) == project.name do
      {:ok, project}
    else
      OpsCenter.Domain.FleetControl
      |> Ash.ActionInput.for_action(:rename_project, %{project: project.slug, name: name}, actor: user)
      |> Ash.run_action()
      |> case do
        # authz: re-read of the row the actor was just allowed to rename
        {:ok, _message} -> {:ok, Ash.get!(Project, project.id, authorize?: false)}
        {:error, error} -> {:error, rename_error_message(error)}
      end
    end
  end

  defp rename_error_message(error) do
    case Ash.Error.to_error_class(error) do
      %Ash.Error.Forbidden{} -> "only a platform admin or the project's owner can rename it"
      %{errors: [%{error: message} | _]} when is_binary(message) -> message
      other -> config_error_message(other)
    end
  end

  defp update_config(project, params, socket) do
    domains =
      (params["domains"] || "")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    domain =
      (params["domain"] || "")
      |> String.trim()
      |> then(fn
        "" -> project.domain
        v -> v
      end)

    attrs = %{
      memory_mb: parse_int(params["memory_mb"], project.memory_mb),
      cpu_units: parse_int(params["cpu_units"], project.cpu_units),
      disk_size_mb: parse_int(params["disk_size_mb"], project.disk_size_mb || 4096),
      target_servers: params["target_servers"] || project.target_servers || [],
      port: parse_int(params["port"], project.port),
      health_path: params["health_path"] || project.health_path,
      playbook: params["playbook"] || project.playbook,
      deploy_strategy: String.to_existing_atom(params["deploy_strategy"] || "self_deploy"),
      domain: domain,
      domains: domains,
      release_name:
        (params["release_name"] || "")
        |> String.trim()
        |> then(fn
          "" -> nil
          v -> v
        end),
      release_module:
        (params["release_module"] || "")
        |> String.trim()
        |> then(fn
          "" -> nil
          v -> v
        end),
      mission_group:
        (params["mission_group"] || "")
        |> String.trim()
        |> then(fn
          "" -> nil
          v -> v
        end)
    }

    case Ash.update(project, attrs, action: :update, actor: socket.assigns.current_user) do
      {:ok, updated} ->
        # The Discord webhook is a credential: stored encrypted, not on the
        # project row. Blank = keep the current one; the checkbox removes it.
        webhook = String.trim(params["discord_webhook_url"] || "")

        cond do
          params["discord_webhook_clear"] == "true" ->
            ProjectWebhook.put(updated, nil)

          webhook != "" ->
            ProjectWebhook.put(updated, webhook)

          true ->
            :ok
        end

        domains_changed =
          project.domain != updated.domain ||
            (project.domains || []) != (updated.domains || [])

        if domains_changed do
          Task.start(fn ->
            OpsCenter.Infrastructure.HAProxyConfigSync.sync_domains(updated)
          end)
        end

        {:noreply,
         socket
         |> assign(project: updated, show_edit_config: false)
         |> put_flash(:info, "MISSION CONFIG UPDATED")}

      {:error, error} ->
        # B-270: surface the actual changeset error instead of a generic flash —
        # silently swallowing it is how a domains edit appeared to "not persist".
        {:noreply, put_flash(socket, :error, "Settings not saved: #{config_error_message(error)}")}
    end
  end

  # Render an Ash update error as a short, field-qualified, operator-readable
  # string (B-270 — the config form used to swallow this into a generic flash).
  @doc false
  def config_error_message(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.map(fn e ->
      field = Map.get(e, :field) || e |> Map.get(:fields, []) |> List.wrap() |> List.first()
      message = Map.get(e, :message) || "is invalid"
      if field, do: "#{config_field_label(field)} #{message}", else: message
    end)
    |> Enum.uniq()
    |> Enum.join("; ")
    |> case do
      "" -> Exception.message(error)
      reasons -> reasons
    end
  end

  # B-5396: the word the settings form uses for a field, where it has one.
  defp config_field_label(:memory_mb), do: "Memory"
  defp config_field_label(:disk_size_mb), do: "Disk"
  defp config_field_label(:cpu_units), do: "CPU units"
  defp config_field_label(:port), do: "Port"
  defp config_field_label(:health_path), do: "Health path"
  defp config_field_label(field), do: field

  defp params_tab(%{"tab" => tab}) when is_binary(tab) do
    case Enum.find(@valid_tabs, &(Atom.to_string(&1) == tab)) do
      nil -> :overview
      t -> t
    end
  end

  defp params_tab(_), do: :overview

  defp pin_intent_to(socket, hash) do
    project = socket.assigns.project
    intent = socket.assigns.intent

    if is_nil(intent) do
      # No intent yet — upsert one with the project's current target_servers.
      # B-270: never fall back to a hardcoded host — "server1" is decommissioned
      # (B-168); an empty target set pins nowhere rather than at a dead host.
      case ProjectIntent.upsert_for_project(
             %{
               project_id: project.id,
               desired_version: hash,
               replica_servers: project.target_servers || [],
               paused: false
             },
             actor: socket.assigns.current_user
           ) do
        {:ok, _} ->
          {:noreply,
           socket
           |> load_mission_data_async()
           |> put_flash(
             :info,
             "#{project.name} is pinned to #{String.slice(hash, 0, 12)}."
           )}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "FAILED TO PIN VERSION")}
      end
    else
      case Ash.update(intent, %{desired_version: hash},
             action: :update,
             actor: socket.assigns.current_user
           ) do
        {:ok, _} ->
          {:noreply,
           socket
           |> load_mission_data_async()
           |> put_flash(
             :info,
             "#{project.name} is pinned to #{String.slice(hash, 0, 12)}."
           )}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "FAILED TO PIN VERSION")}
      end
    end
  end

  # B-5260: may the viewer open this project's page (the other environment)?
  defp can_open_project?(socket, project_id) do
    OpsCenter.Access.fleet_operator?(socket.assigns.current_user) or
      project_id in (socket.assigns[:member_project_ids] || [])
  end

  defp load_project_by_slug(slug, _user) do
    # We do not authorize at the read layer here — `require_project_access/2`
    # in mount runs against the resolved project_id and is the authoritative
    # gate. Reading without an actor sidesteps Project policies that filter
    # on platform_role and would 404 otherwise.
    Project
    |> Ash.Query.filter(slug == ^slug)
    |> Ash.Query.limit(1)
    # authz: project access checked in mount (require_project_access); data is this project only
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, [project | _]} -> {:ok, project}
      _ -> :error
    end
  end

  # B-3314: runs inside the :mission_data task and returns the assigns as one
  # map; apply_tab_result(:mission_data, ...) applies it to the socket.
  defp build_mission_data(%Project{} = project) do
    intent = load_intent(project.id)
    replicas = load_replicas(project.id)
    decisions = load_recent_decisions(project.id)
    artifact = load_artifact(project.id, intent && intent.desired_version)
    artifacts = load_artifacts(project.id)
    server_index = load_server_index()

    rows = build_replica_rows(intent, replicas, decisions, server_index, artifact)

    bindings = load_bindings(project.slug)
    deployments = load_deployments(project.id)
    log_findings = load_log_findings(project.slug)

    github_state = load_github_state(project.id)

    %{
      app_health: load_app_health(project.id),
      github_state: github_state,
      pending_update: pending_update(project, intent, replicas, decisions, github_state),
      intent: intent,
      replicas: replicas,
      replica_rows: rows,
      host_agents: load_host_agents(project),
      decisions: decisions,
      current_artifact: artifact,
      artifact_view: pick_artifact_view(intent, artifact, artifacts),
      artifacts: artifacts,
      drift_count: Enum.count(rows, & &1.drift?),
      bindings: bindings,
      deployments: deployments,
      log_findings: log_findings,
      dependency_snapshot: load_dependency_snapshot(project.id),
      activity_timeline: build_activity_timeline(decisions, deployments, log_findings)
    }
  end

  # Pick the most informative artifact to render in the Overview's
  # "Current Artifact" card.
  #
  # The intent's `desired_version` is supposed to be the artifact hash
  # (post-Phase-2), but the GitHub webhook still writes a git SHA placeholder
  # until a `BuildArtifact :ready` row promotes it. So `for_hash` can return
  # nil even when the project has plenty of artifacts. Fall back to:
  #   1. exact hash match → kind: :match
  #   2. source_ref match (build for the same git SHA) → :source_match
  #   3. any :ready artifact for the project → :fallback_ready
  #   4. any artifact regardless of status → :fallback_any
  #   5. nothing built yet → :none
  defp pick_artifact_view(_intent, %BuildArtifact{} = artifact, _artifacts) do
    %{kind: :match, artifact: artifact}
  end

  defp pick_artifact_view(nil, _artifact, _artifacts), do: %{kind: :none, artifact: nil}

  defp pick_artifact_view(intent, nil, artifacts) do
    source_match =
      intent.desired_source_ref &&
        Enum.find(artifacts, &(&1.source_ref == intent.desired_source_ref))

    cond do
      not is_nil(source_match) ->
        %{kind: :source_match, artifact: source_match}

      latest_ready = Enum.find(artifacts, &(&1.status == :ready)) ->
        %{kind: :fallback_ready, artifact: latest_ready}

      latest_any = List.first(artifacts) ->
        %{kind: :fallback_any, artifact: latest_any}

      true ->
        %{kind: :none, artifact: nil}
    end
  end

  # Merge reconciler decisions, deployments, and log findings into one
  # chronologically-sorted event stream for the Activity tab.
  defp build_activity_timeline(decisions, deployments, log_findings) do
    decision_events =
      Enum.map(decisions, fn d ->
        %{
          kind: :decision,
          at: d.inserted_at,
          title: "Reconciler: #{d.decision}",
          subtitle: decision_server_name(d),
          detail: d.reason,
          tone: decision_tone(d.decision)
        }
      end)

    deploy_events =
      Enum.map(deployments, fn d ->
        %{
          kind: :deployment,
          at: d.started_at || d.inserted_at,
          title: "Deploy: #{d.version || "—"}",
          subtitle: d.triggered_by || "—",
          detail: "#{d.strategy} // #{d.status}",
          tone: deployment_tone(d.status)
        }
      end)

    finding_events =
      Enum.map(log_findings, fn f ->
        %{
          kind: :finding,
          at: f.detected_at,
          title: f.message,
          subtitle: "rule: #{f.rule_name}",
          detail: "severity: #{f.severity}",
          tone: finding_tone(f.severity)
        }
      end)

    (decision_events ++ deploy_events ++ finding_events)
    |> Enum.reject(&is_nil(&1.at))
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
    |> Enum.take(40)
  end

  # ReconcilerDecision has no `:server_name` attribute; the canonical server
  # name lives in `metadata["server_name"]` (written by the reconciler when
  # it records the row). Fall back to a short form of the server_id UUID
  # so a malformed metadata record still renders something useful.
  defp decision_server_name(%{metadata: %{"server_name" => name}}) when is_binary(name), do: name
  defp decision_server_name(%{server_id: id}) when is_binary(id), do: String.slice(id, 0, 8)
  defp decision_server_name(_), do: "—"

  defp artifact_card_title(%{kind: :match}), do: "Current Artifact"
  defp artifact_card_title(%{kind: :source_match}), do: "Latest Build (source match)"
  defp artifact_card_title(%{kind: :fallback_ready}), do: "Available Ready Artifact"
  defp artifact_card_title(%{kind: :fallback_any}), do: "Available Artifact (any status)"
  defp artifact_card_title(%{kind: :none}), do: "Current Artifact"
  defp artifact_card_title(_), do: "Current Artifact"

  defp artifact_view_note(%{kind: :source_match}), do: "intent.desired_version not found; matched by git SHA"

  defp artifact_view_note(%{kind: :fallback_ready}), do: "intent.desired_version doesn't match any artifact yet"

  defp artifact_view_note(%{kind: :fallback_any}), do: "no :ready artifact for this mission yet"

  defp artifact_view_note(_), do: ""

  defp decision_tone(:converged), do: :ok
  defp decision_tone(:apply_version), do: :warn
  defp decision_tone(:apply_config), do: :warn
  defp decision_tone(:await_artifact), do: :info
  defp decision_tone(:await_heartbeat), do: :info
  defp decision_tone(:paused), do: :muted
  defp decision_tone(_), do: :muted

  defp deployment_tone(:succeeded), do: :ok
  defp deployment_tone(:running), do: :info
  defp deployment_tone(:queued), do: :info
  defp deployment_tone(:failed), do: :error
  defp deployment_tone(_), do: :muted

  defp finding_tone(:critical), do: :error
  defp finding_tone(:warning), do: :warn
  defp finding_tone(_), do: :info

  defp load_intent(project_id) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case ProjectIntent.for_project(project_id, authorize?: false) do
      {:ok, intent} -> intent
      _ -> nil
    end
  end

  defp load_replicas(project_id) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case ReplicaState.for_project(project_id, authorize?: false) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp load_recent_decisions(project_id) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case ReconcilerDecision.recent_for_project(project_id, authorize?: false) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp load_artifact(_project_id, nil), do: nil

  defp load_artifact(project_id, hash) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case BuildArtifact.for_hash(project_id, hash, authorize?: false) do
      {:ok, artifact} -> artifact
      _ -> nil
    end
  end

  defp load_artifacts(project_id) do
    query =
      BuildArtifact
      |> Ash.Query.filter(project_id == ^project_id)
      |> Ash.Query.sort(build_finished_at: :desc, inserted_at: :desc)

    # authz: project access checked in mount (require_project_access); data is this project only
    case SafeRead.read(query, authorize?: false) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp load_bindings(project_slug) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case ContainerBinding.list_for_project(project_slug, authorize?: false) do
      {:ok, list} -> Enum.sort_by(list, & &1.env_var_name)
      _ -> []
    end
  end

  defp load_deployments(project_id) do
    query =
      Deployment
      |> Ash.Query.filter(project_id == ^project_id)
      |> Ash.Query.sort(started_at: :desc)
      |> Ash.Query.limit(20)

    # authz: project access checked in mount (require_project_access); data is this project only
    case SafeRead.read(query, authorize?: false) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp load_log_findings(project_slug) do
    service_scopes = load_service_scopes(project_slug)

    LogFinding
    |> Ash.Query.filter(scope_key in ^service_scopes and status in [:new, :acknowledged])
    |> Ash.Query.sort(detected_at: :desc)
    |> Ash.Query.limit(10)
    # authz: project access checked in mount (require_project_access); data is this project only
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp load_service_scopes(project_slug) do
    scopes = [project_slug]

    # authz: project access checked in mount (require_project_access); data is this project only
    extra =
      case ContainerBinding.list_for_project(project_slug, authorize?: false) do
        {:ok, bindings} ->
          bindings
          |> Enum.map(& &1.secret_service)
          |> Enum.reject(&is_nil/1)

        _ ->
          []
      end

    Enum.uniq(scopes ++ extra)
  end

  defp load_database(database_name) when is_binary(database_name) do
    Database
    |> Ash.Query.filter(name == ^database_name and engine != :redis)
    |> Ash.Query.limit(1)
    # authz: project access checked in mount (require_project_access); data is this project only
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, [db | _]} -> db
      _ -> nil
    end
  end

  defp load_database(_), do: nil

  defp load_memberships_with_users(project_id) do
    memberships_query =
      ProjectMembership
      |> Ash.Query.filter(project_id == ^project_id)
      |> Ash.Query.sort(inserted_at: :asc)

    # authz: project access checked in mount (require_project_access); data is this project only
    memberships =
      case SafeRead.read(memberships_query, authorize?: false) do
        {:ok, list} -> list
        _ -> []
      end

    # authz: user list for the team tab, built only when can_manage
    user_by_id =
      case SafeRead.read(User, authorize?: false) do
        {:ok, users} -> Map.new(users, &{&1.id, &1})
        _ -> %{}
      end

    memberships
    |> Enum.map(fn m -> {m, Map.get(user_by_id, m.user_id)} end)
    |> Enum.reject(fn {_, u} -> is_nil(u) end)
  end

  defp load_server_index do
    # authz: server-name index for display; project access checked in mount
    case SafeRead.read(Server, authorize?: false) do
      {:ok, servers} -> Map.new(servers, &{&1.name, &1})
      _ -> %{}
    end
  end

  # The host agent runs on the servers, not in a VM: ask each one (B-5043).
  defp load_host_agents(%Project{system: true, slug: "fusebox"} = project),
    do: OpsCenter.ControlPlane.HostAgents.status(expected: project.branch)

  defp load_host_agents(_project), do: []

  defp host_agent_project?(%Project{system: true, slug: "fusebox"}), do: true
  defp host_agent_project?(_project), do: false

  defp build_replica_rows(nil, _replicas, _decisions, _idx, _artifact), do: []

  defp build_replica_rows(intent, replicas, decisions, server_index, artifact) do
    replica_by_server_id = Map.new(replicas, &{&1.server_id, &1})

    decision_by_server_id =
      decisions |> Map.new(&{&1.server_id, &1}) |> drop_older_per_key(decisions)

    Enum.map(intent.replica_servers || [], fn name ->
      server = Map.get(server_index, name)
      replica = server && Map.get(replica_by_server_id, server.id)
      decision = server && Map.get(decision_by_server_id, server.id)

      drift? = drift?(intent, replica)

      %{
        server_name: name,
        replica: replica,
        decision: decision,
        artifact: artifact,
        drift?: drift?,
        paused?: intent.paused
      }
    end)
  end

  # decisions are already sorted desc; this picks the latest per server_id
  defp drop_older_per_key(_existing, decisions) do
    Enum.reduce(decisions, %{}, fn d, acc -> Map.put_new(acc, d.server_id, d) end)
  end

  defp drift?(_intent, nil), do: true

  defp drift?(intent, %{health: h, observed_version: v}) do
    cond do
      h in [:down, :unknown, :missing] -> true
      is_nil(v) -> true
      v != intent.desired_version -> true
      true -> false
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={@project.name}
      subtitle={"#{@project.domain || @project.slug} // #{@project.repo}"}
    >
      <:actions>
        <%!-- B-26: the stage the app gets (OPS_CENTER_STAGE); unmarked counts as test. --%>
        <span
          id="project-stage"
          class={[
            "badge badge-sm font-mono tracking-wider",
            if(OpsCenter.Projects.Stage.production?(@project),
              do: "badge-outline",
              else: "badge-warning"
            )
          ]}
          title="Mark a real site live with set_project_environment; until then it gets the TEST banner and noindex."
        >
          {OpsCenter.Projects.Stage.label(@project)}
        </span>
        <%!-- B-3314: header status arrives with the mission-data load; show a
        skeleton instead of a misleading "NO INTENT" while it is in flight. --%>
        <.tab_loading :if={!@mission_data_loaded} label="STATUS" />
        <.mission_status_pill :if={@mission_data_loaded} drift_count={@drift_count} intent={@intent} />
        <span
          :if={@mission_data_loaded && @intent && @intent.desired_version}
          class="badge badge-outline font-mono text-xs"
        >
          {short_hash(@intent.desired_version)}
        </span>
        <button
          :if={@can_deploy && @intent && !@intent.paused}
          class="btn btn-sm btn-warning btn-outline tracking-wider"
          phx-click="pause_intent"
          data-confirm="Pause the reconciler for this mission?"
        >
          PAUSE
        </button>
        <button
          :if={@can_deploy && @intent && @intent.paused}
          class="btn btn-sm btn-success tracking-wider"
          phx-click="resume_intent"
        >
          RESUME
        </button>
      </:actions>
    </.page_header>

    <EnvironmentSwitch.environment_switch :if={@env_switch} switch={@env_switch} tab={@active_tab} />
    <.link
      :if={is_nil(@env_switch) and @env_setup?}
      navigate={EnvironmentSwitch.setup_path(@project)}
      data-env-setup
      class="mb-4 inline-block font-mono text-xs uppercase tracking-wider opacity-60 hover:opacity-100 hover:text-primary"
    >
      Environments: set up test / live →
    </.link>

    <.tab_nav tabs={@tabs} active_tab={@active_tab} />

    <%!-- B-3314: skeletons show for a tab's FIRST load; later background
    refreshes keep the previous data visible and swap it in atomically. --%>
    <div :if={@active_tab == :overview}>
      <.tab_loading :if={@tab_loading[:overview] && !@progress} label="PROGRESS" />
      <.progress_panel :if={@progress} progress={@progress} project={@project} />
    </div>

    <div :if={@active_tab == :snapshot}>
      <.tab_loading :if={!@mission_data_loaded} label="SNAPSHOT" />
      <.overview_panel
        :if={@mission_data_loaded}
        project={@project}
        intent={@intent}
        replica_rows={@replica_rows}
        decisions={@decisions}
        artifact_view={@artifact_view}
        log_findings={@log_findings}
        deployments={@deployments}
        app_health={@app_health}
        github_state={@github_state}
        pending_update={@pending_update}
      />
    </div>

    <div :if={@active_tab == :versions}>
      <.tab_loading :if={!@mission_data_loaded} label="VERSIONS" />
      <.versions_panel
        :if={@mission_data_loaded}
        artifacts={@artifacts}
        intent={@intent}
        can_deploy={@can_deploy}
        dependency_snapshot={@dependency_snapshot}
      />
    </div>

    <div :if={@active_tab == :replicas}>
      <.tab_loading :if={!@mission_data_loaded} label="REPLICAS" />
      <.host_agents_panel
        :if={@mission_data_loaded and host_agent_project?(@project)}
        agents={@host_agents}
        expected={@project.branch}
      />
      <.replicas_panel
        :if={@mission_data_loaded and not host_agent_project?(@project)}
        replica_rows={@replica_rows}
        intent={@intent}
      />
    </div>

    <div :if={@active_tab == :config}>
      <.tab_loading :if={!@mission_data_loaded} label="CONFIG" />
      <.config_panel
        :if={@mission_data_loaded}
        bindings={@bindings}
        intent={@intent}
        replica_rows={@replica_rows}
      />
    </div>

    <div :if={@active_tab == :activity}>
      <.tab_loading :if={!@mission_data_loaded} label="ACTIVITY" />
      <.activity_panel :if={@mission_data_loaded} events={@activity_timeline} />
    </div>

    <div :if={@active_tab == :pipeline}>
      <.tab_loading :if={!@mission_data_loaded} label="PIPELINE" />
      <.pipeline_panel
        :if={@mission_data_loaded}
        project={@project}
        deployments={@deployments}
        pipeline_build_queue={@pipeline_build_queue}
        pipeline_active_build={@pipeline_active_build}
        pipeline_errors={@pipeline_errors}
        pipeline_errors_loading={@pipeline_errors_loading}
        pipeline_errors_error={@pipeline_errors_error}
      />
      <OpsCenterWeb.Components.AnonymisePanel.panel
        :if={@project.environment == :test}
        result={@anonymise}
      />
    </div>

    <div :if={@active_tab == :settings}>
      <.tab_loading :if={@tab_loading[:settings_team] && !@settings_team_loaded} label="OPERATORS" />
      <.settings_panel
        :if={!(@tab_loading[:settings_team] && !@settings_team_loaded)}
        project={@project}
        members={@members}
        can_manage={@can_manage}
        show_add_member={@show_add_member}
        show_edit_config={@show_edit_config}
        discord_webhook_configured?={assigns[:discord_webhook_configured?] || false}
        all_users={@all_users}
        available_users={@available_users}
        provisioning={@provisioning}
        provision_log={@provision_log}
      />
      <.source_panel
        :if={source_editable?(@current_user, @project)}
        project={@project}
        review={assigns[:repo_review]}
        error={assigns[:repo_error]}
      />
    </div>

    <div :if={@active_tab == :database}>
      <.tab_loading :if={@tab_loading[:database] && !@database_loaded} label="DATABASE" />
      <.database_panel
        :if={!(@tab_loading[:database] && !@database_loaded)}
        database={@database}
        project={@project}
      />
      <OpsCenterWeb.Components.AnonymisePanel.panel result={@anonymise} />
    </div>

    <div :if={@active_tab == :domains}>
      <.tab_loading :if={!@mission_data_loaded} label="DOMAINS" />
      <.domains_panel :if={@mission_data_loaded} project={@project} replica_rows={@replica_rows} />
    </div>

    <div :if={@active_tab == :crons}>
      <.live_component
        module={OpsCenterWeb.MissionLive.CronsComponent}
        id="crons"
        project={@project}
        current_user={@current_user}
        admin?={@current_user && @current_user.platform_role == :admin}
      />
    </div>

    <div :if={@active_tab == :processes}>
      <.live_component
        module={OpsCenterWeb.MissionLive.ProcessesComponent}
        id="processes"
        project={@project}
        current_user={@current_user}
        admin?={@current_user && @current_user.platform_role == :admin}
      />
    </div>

    <div :if={@active_tab == :metrics}>
      <.tab_loading :if={@tab_loading[:metrics] && @app_metrics == nil} label="METRICS" />
      <div :if={!(@tab_loading[:metrics] && @app_metrics == nil)} class="space-y-4">
        <.trends_panel trends={@app_trends} />
        <.metrics_panel rows={@app_metrics} project={@project} />
      </div>
    </div>

    <div :if={@active_tab == :traffic}>
      <.tab_loading
        :if={@tab_loading[:traffic] && !@traffic_report && !@traffic_error}
        label="TRAFFIC"
      />
      <.traffic_panel
        :if={!(@tab_loading[:traffic] && !@traffic_report && !@traffic_error)}
        report={@traffic_report}
        project={@project}
        error={@traffic_error}
      />
    </div>

    <div :if={@active_tab == :logs}>
      <.sigint_panel
        project={@project}
        sigint_logs={@sigint_logs}
        sigint_hits={@sigint_hits}
        sigint_loading={@sigint_loading}
        sigint_selected_log={@sigint_selected_log}
        sigint_error={@sigint_error}
        sigint_filters={@sigint_filters}
        sigint_live_tail={@sigint_live_tail}
      />
    </div>
    """

    # ── Inline render helpers ────────────────────────────────────────────
  end

  # B-3314: skeleton shown while a tab's first load is in flight. Background
  # refreshes keep the previous data visible instead of blanking the panel.
  attr :label, :string, required: true

  defp tab_loading(assigns) do
    ~H"""
    <div
      id={"tab-loading-#{@label}"}
      class="flex justify-center items-center gap-3 py-10 text-base-content/40 font-mono text-xs tracking-widest uppercase"
    >
      <span class="loading loading-bars loading-sm text-primary"></span>
      <span>// ACQUIRING {@label} TELEMETRY</span>
    </div>
    """
  end

  attr :progress, :map, required: true
  attr :project, :any, required: true

  defp progress_panel(assigns) do
    ~H"""
    <div id="mission-progress" class="space-y-6">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 class="text-lg font-bold tracking-wider text-primary uppercase glow-cyan">
            Mission progress
          </h2>
          <p class="text-xs text-base-content/50 font-mono">
            // under way · planned · shipped · not yet trusted · situations
          </p>
        </div>
        <div class="flex items-center gap-3">
          <span class="text-xs text-base-content/40 font-mono">
            as of {format_time(@progress.fetched_at)}
          </span>
          <button class="btn btn-sm btn-outline tracking-wider" phx-click="refresh_progress">
            REFRESH
          </button>
        </div>
      </div>

      <div class="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-6 gap-3">
        <.progress_stat
          label="Families under way"
          value={@progress.counts.families}
          tone="warning"
          hint="active epics"
        />
        <.progress_stat label="Open" value={@progress.counts.open} hint="planned tickets" />
        <.progress_stat
          label="Shipped"
          value={@progress.counts.closed}
          tone="success"
          hint="where we came from"
        />
        <.progress_stat
          label="Soaking"
          value={@progress.counts.soaking}
          tone="warning"
          hint="deployed, untrusted"
        />
        <.progress_stat
          label="Awaiting deploy"
          value={@progress.counts.awaiting_deploy}
          tone="error"
          hint="not in prod"
        />
        <.progress_stat
          label="Situations"
          value={@progress.counts.situations}
          tone={if(@progress.counts.situations > 0, do: "warning", else: "info")}
          hint="SOC insight"
        />
      </div>

      <div class="grid grid-cols-1 xl:grid-cols-3 gap-6">
        <div class="xl:col-span-2 space-y-6">
          <.progress_band
            title="Families under way"
            subtitle="top 6 epics with work in flight"
            count={@progress.counts.families}
            tone="warning"
          >
            <div
              :if={@progress.families == []}
              class="cyber-card p-4 text-xs text-base-content/40 italic"
            >
              No family has work in flight for this mission.
            </div>
            <div :for={family <- @progress.families} class="cyber-card p-4">
              <div class="flex items-start justify-between gap-3 mb-2">
                <div class="min-w-0">
                  <h3 class="text-sm font-bold text-primary font-mono truncate">{family.name}</h3>
                  <p class="text-xs text-base-content/50">
                    {family.count} ticket(s) · {Enum.join(
                      Enum.map(family.statuses, &status_label/1),
                      ", "
                    )}
                  </p>
                </div>
                <span class={["badge badge-sm shrink-0 ", impact_class(family.max_impact)]}>
                  I{family.max_impact}
                </span>
              </div>
              <div :if={family.claimants != []} class="flex flex-wrap gap-1 mb-2">
                <span
                  :for={claimant <- family.claimants}
                  class="badge badge-xs badge-info font-mono"
                >{claimant}</span>
              </div>
              <ul class="space-y-1">
                <li :for={item <- family.items} class="flex items-center gap-2 text-xs">
                  <.link
                    navigate={~p"/backlog/#{item.number}"}
                    class="font-mono text-primary hover:underline"
                  >{item.number}</.link>
                  <span class="truncate text-base-content/70">{item.title}</span>
                  <span class={["badge badge-xs ml-auto shrink-0 ", status_class(item.status)]}>{status_label(
                    item.status
                  )}</span>
                </li>
              </ul>
            </div>
          </.progress_band>

          <div id="campaigns-in-flight">
            <.progress_band
              title="Campaigns in flight"
              subtitle="top 6 · stage · one metric each"
              count={@progress.counts.campaigns}
              tone="success"
            >
              <div
                :if={@progress.campaigns == []}
                class="cyber-card p-4 text-xs text-base-content/40 italic"
              >
                No campaign is in flight for this mission.
              </div>
              <div
                :for={campaign <- @progress.campaigns}
                id={"campaign-#{campaign.slug}"}
                class="cyber-card p-4"
              >
                <div class="flex items-start justify-between gap-3 mb-2">
                  <div class="min-w-0">
                    <h3 class="text-sm font-bold text-primary font-mono truncate">
                      {campaign.name}
                    </h3>
                    <p class="text-xs text-base-content/50">
                      {campaign.stage_label} · {campaign.primary_metric_key}: {campaign.metric_display}
                    </p>
                  </div>
                  <span class={["badge badge-sm shrink-0 ", impact_class(campaign.impact)]}>
                    I{campaign.impact}
                  </span>
                </div>
                <div class="flex flex-wrap gap-1 mb-2">
                  <span
                    :for={claimant <- campaign.claimant_badges}
                    class="badge badge-xs badge-info font-mono"
                  >{claimant}</span>
                  <span :if={campaign.paused} class="badge badge-xs badge-error">paused</span>
                  <span :if={campaign.blocked} class="badge badge-xs badge-warning">blocked</span>
                  <span
                    :if={campaign.trust == "vendor_reported"}
                    class="badge badge-xs badge-outline"
                  >vendor-reported</span>
                </div>
                <.link
                  navigate={~p"/campaigns/#{campaign.slug}"}
                  class="text-xs text-primary hover:underline"
                >timeline →</.link>
              </div>
            </.progress_band>
          </div>

          <.progress_band
            title="Open backlogs"
            subtitle="top 25 · impact desc · oldest first"
            count={@progress.counts.open}
          >
            <div class="flex justify-end mb-2">
              <.link
                navigate={~p"/backlog?project=#{@project.slug}"}
                class="text-xs text-primary hover:underline"
              >
                full queue →
              </.link>
            </div>
            <div :if={@progress.open == []} class="cyber-card p-4">
              <.empty_state message="No open backlogs for this mission" icon_name="hero-inbox" />
            </div>
            <div :if={@progress.open != []} class="cyber-card overflow-x-auto">
              <table class="table table-xs" id="open-backlogs">
                <thead>
                  <tr>
                    <th class="uppercase tracking-wider">#</th>
                    <th class="uppercase tracking-wider">Ticket</th>
                    <th class="uppercase tracking-wider">Family</th>
                    <th class="uppercase tracking-wider">Impact</th>
                    <th class="uppercase tracking-wider">Age</th>
                    <th class="uppercase tracking-wider">Owner</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={item <- @progress.open}>
                    <td class="font-mono text-primary">
                      <.link navigate={~p"/backlog/#{item.number}"} class="hover:underline">
                        {item.number}
                      </.link>
                    </td>
                    <td class="max-w-md">
                      <span class="block truncate" title={item.title}>{item.title}</span>
                    </td>
                    <td class="font-mono text-xs text-base-content/60">{item.family || "—"}</td>
                    <td>
                      <span class={["badge badge-xs ", impact_class(item.impact)]}>
                        I{item.impact || "?"}
                      </span>
                    </td>
                    <td class="font-mono text-xs">{age_label(item.age_days)}</td>
                    <td class="font-mono text-xs text-base-content/60">
                      {Enum.join(item.claimants, ", ")}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </.progress_band>
        </div>

        <div class="space-y-6">
          <.progress_band
            title="Recently closed"
            subtitle="last 12 shipped · newest first"
            count={@progress.counts.closed}
            tone="success"
          >
            <div :if={@progress.closed == []} class="cyber-card p-4">
              <.empty_state message="Nothing shipped yet" icon_name="hero-check-circle" />
            </div>
            <div :for={item <- @progress.closed} class="cyber-card p-3" id={"closed-#{item.number}"}>
              <div class="flex items-center gap-2">
                <.link
                  navigate={~p"/backlog/#{item.number}"}
                  class="font-mono text-primary text-xs hover:underline"
                >{item.number}</.link>
                <span class="text-sm truncate">{item.title}</span>
                <span class={["badge badge-xs ml-auto shrink-0 ", impact_class(item.impact)]}>
                  I{item.impact || "?"}
                </span>
              </div>
              <div class="flex flex-wrap gap-x-3 mt-1 text-xs text-base-content/50">
                <span class="font-mono">
                  {Calendar.strftime(item.closed_at, "%Y-%m-%d")}
                  <span :if={item.approximate?} title="predates the shipped activity trail">~</span>
                </span>
                <span>{item.days_ago}d ago</span>
                <span :if={item.family} class="font-mono">{item.family}</span>
              </div>
            </div>
          </.progress_band>
        </div>
      </div>

      <div class="grid grid-cols-1 xl:grid-cols-2 gap-6">
        <.progress_band
          title="Soaking · not in prod"
          subtitle="deployed and observing / owed a deploy"
          count={@progress.counts.soaking + @progress.counts.awaiting_deploy}
          tone="warning"
        >
          <div :if={@progress.soaking == [] && @progress.awaiting_deploy == []} class="cyber-card p-4">
            <.empty_state message="Nothing soaking or awaiting deploy" icon_name="hero-hourglass" />
          </div>
          <div :if={@progress.soaking != []} class="mb-3 space-y-2">
            <p class="text-xs text-warning/80 font-bold tracking-wider uppercase">
              SOAK // deployed, not yet trusted
            </p>
            <div
              :for={item <- @progress.soaking}
              class={[
                "cyber-card p-3",
                item.graduation_ready? && "border-warning/60"
              ]}
              id={"soak-#{item.number}"}
            >
              <div class="flex items-center gap-2">
                <.link
                  navigate={~p"/backlog/#{item.number}"}
                  class="font-mono text-primary text-xs hover:underline"
                >{item.number}</.link>
                <span class="text-sm truncate">{item.title}</span>
                <span
                  :if={item.graduation_ready?}
                  class="badge badge-xs badge-warning ml-auto shrink-0"
                >graduation due</span>
                <span
                  :if={!item.graduation_ready?}
                  class="badge badge-xs badge-outline ml-auto shrink-0"
                >soaking</span>
              </div>
              <div class="flex flex-wrap gap-x-3 mt-1 text-xs text-base-content/50 font-mono">
                <span>until: {soak_until_label(item.soak_until)}</span>
                <span class="truncate" title={item.soak_rule || ""}>
                  rule: {item.soak_rule || "unspecified"}
                </span>
              </div>
            </div>
          </div>
          <div :if={@progress.awaiting_deploy != []} class="space-y-2">
            <p class="text-xs text-error/80 font-bold tracking-wider uppercase">
              IMPLEMENTED LOCAL // code on a checkout, owed a deploy
            </p>
            <div
              :for={item <- @progress.awaiting_deploy}
              class="cyber-card p-3"
              id={"awaiting-deploy-#{item.number}"}
            >
              <div class="flex items-center gap-2">
                <.link
                  navigate={~p"/backlog/#{item.number}"}
                  class="font-mono text-primary text-xs hover:underline"
                >{item.number}</.link>
                <span class="text-sm truncate">{item.title}</span>
                <span class="font-mono text-xs text-base-content/50 ml-auto shrink-0">
                  {Enum.join(item.implemented_local_claimants, ", ")}
                </span>
              </div>
            </div>
          </div>
        </.progress_band>

        <.progress_band
          title="SOC insights"
          subtitle="top 8 correlated situations naming this mission"
          count={@progress.counts.situations}
        >
          <div :if={@progress.situations == []} class="cyber-card p-4">
            <.empty_state message="No open situations for this mission" icon_name="hero-shield-check" />
          </div>
          <div
            :for={situation <- @progress.situations}
            class="cyber-card p-3"
            id={"situation-#{situation.id}"}
          >
            <div class="flex items-center gap-2 min-w-0">
              <span class={["badge badge-sm font-mono ", situation_band_class(situation.band)]}>
                {situation.band} · {situation.score}
              </span>
              <span class="text-sm font-medium truncate">{situation.title}</span>
              <span class={[
                "badge badge-xs ml-auto shrink-0 ",
                situation_owner_class(situation.ownership)
              ]}>{situation.ownership}</span>
            </div>
            <div class="flex flex-wrap gap-x-3 mt-1 text-xs text-base-content/50">
              <span class="font-mono">{Enum.join(situation.projects, " · ")}</span>
              <span>{situation.member_count} signal(s)</span>
              <span :if={situation.disposition}>you: {situation.disposition}</span>
              <span :if={situation.shadow_disposition}>sage: {situation.shadow_disposition}</span>
            </div>
          </div>
          <p :if={@progress.situations != []} class="text-xs text-base-content/40 mt-2">
            Shadow output — no situation here changes alerting, routing or approval.
          </p>
        </.progress_band>
      </div>
    </div>
    """

    # ── B-3140: project progress (situational awareness) ──────────────────
  end

  attr :label, :string, required: true
  attr :value, :integer, required: true
  attr :tone, :string, default: "info"
  attr :hint, :string, default: nil

  defp progress_stat(assigns) do
    ~H"""
    <div class="cyber-card p-3">
      <div class="text-[0.6rem] tracking-widest uppercase text-base-content/50">{@label}</div>
      <div class={["text-2xl font-bold font-mono mt-1 ", progress_tone_class(@tone)]}>{@value}</div>
      <div :if={@hint} class="text-[0.6rem] text-base-content/40">{@hint}</div>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :count, :integer, default: nil
  attr :tone, :string, default: "info"
  slot :inner_block, required: true

  defp progress_band(assigns) do
    ~H"""
    <section>
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class={["text-sm font-bold tracking-wider uppercase ", progress_tone_class(@tone)]}>
          {@title}
        </h3>
        <span :if={@subtitle} class="text-xs text-base-content/40">{@subtitle}</span>
        <span :if={not is_nil(@count)} class="badge badge-xs badge-ghost">{@count}</span>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  defp progress_tone_class("warning"), do: "text-warning"
  defp progress_tone_class("success"), do: "text-success"
  defp progress_tone_class("error"), do: "text-error"
  defp progress_tone_class(_), do: "text-primary"

  defp impact_class(impact) when is_integer(impact) and impact >= 4, do: "badge-error"
  defp impact_class(impact) when is_integer(impact) and impact >= 3, do: "badge-warning"
  defp impact_class(_), do: "badge-ghost"

  defp status_class(:soak), do: "badge-warning"
  defp status_class(:implemented_local), do: "badge-info"
  defp status_class(:partial), do: "badge-info"
  defp status_class(:design), do: "badge-outline"
  defp status_class(_), do: "badge-ghost"

  defp status_label(status) when is_atom(status), do: status |> Atom.to_string() |> String.replace("_", " ")

  defp status_label(other), do: to_string(other)

  defp age_label(nil), do: "—"
  defp age_label(days), do: "#{days}d"

  defp soak_until_label(nil), do: "open-ended"
  defp soak_until_label(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d")

  defp situation_band_class("P1"), do: "badge-error"
  defp situation_band_class("P2"), do: "badge-warning"
  defp situation_band_class("P3"), do: "badge-info"
  defp situation_band_class(_), do: "badge-ghost"

  defp situation_owner_class("unowned"), do: "badge-outline"
  defp situation_owner_class("stalled"), do: "badge-error"
  defp situation_owner_class("needs_human"), do: "badge-warning"
  defp situation_owner_class(owner) when owner in ["in_flight", "partial"], do: "badge-info"
  defp situation_owner_class(_), do: "badge-ghost"

  attr :drift_count, :integer, required: true
  attr :intent, :any, default: nil

  defp mission_status_pill(assigns) do
    ~H"""
    <span :if={@intent && @intent.paused} class="badge badge-warning tracking-wider">
      PAUSED
    </span>
    <span
      :if={(!@intent || !@intent.paused) && @drift_count > 0}
      class="badge badge-error tracking-wider"
    >
      DRIFT × {@drift_count}
    </span>
    <span
      :if={(!@intent || !@intent.paused) && @drift_count == 0 && @intent}
      class="badge badge-success tracking-wider"
    >
      CONVERGED
    </span>
    <span
      :if={!@intent}
      class="badge badge-ghost tracking-wider"
    >
      NO INTENT
    </span>
    """
  end

  attr :project, :any, required: true
  attr :intent, :any, default: nil
  attr :replica_rows, :list, default: []
  attr :decisions, :list, default: []
  attr :artifact_view, :map, default: %{kind: :none, artifact: nil}
  attr :log_findings, :list, default: []
  attr :deployments, :list, default: []
  attr :app_health, :any, default: nil
  attr :github_state, :any, default: nil
  attr :pending_update, :any, default: nil

  defp overview_panel(assigns) do
    ~H"""
    <div class="grid grid-cols-1 md:grid-cols-3 gap-4 mb-6">
      <%!-- Mission identity --%>
      <.dossier_card title="Mission Profile" subtitle="core configuration">
        <:field label="Slug">{@project.slug}</:field>
        <:field label="Branch">{@project.branch}</:field>
        <:field label="Domain">{@project.domain}</:field>
        <:field label="Repo">{@project.repo}</:field>
        <:field label="Replicas">
          {Enum.join(@project.target_servers || [], ", ")}
        </:field>
      </.dossier_card>

      <%!-- Desired state --%>
      <.dossier_card title="Desired State" subtitle="ProjectIntent">
        <:field label="Version">
          <span :if={@intent && @intent.desired_version} class="font-mono">
            {short_hash(@intent.desired_version)}
          </span>
          <span :if={!@intent || !@intent.desired_version} class="text-base-content/40">—</span>
        </:field>
        <:field label="Source ref">
          <span :if={@intent && @intent.desired_source_ref} class="font-mono">
            {short_hash(@intent.desired_source_ref)}
          </span>
          <span :if={!@intent || !@intent.desired_source_ref} class="text-base-content/40">—</span>
        </:field>
        <:field label="Source branch">
          {(@intent && @intent.source_branch) || "—"}
        </:field>
        <:field :if={@github_state} label="GitHub head">
          <span
            :if={
              @intent && @intent.desired_source_ref &&
                @intent.desired_source_ref == @github_state.github_sha
            }
            class="font-mono text-success"
          >
            {short_hash(@github_state.github_sha)} ✓
          </span>
          <span
            :if={
              @intent && @intent.desired_source_ref &&
                @intent.desired_source_ref != @github_state.github_sha
            }
            class="font-mono text-warning"
          >
            {short_hash(@github_state.github_sha)} ← divergence
          </span>
          <span :if={!@intent || !@intent.desired_source_ref} class="font-mono">
            {short_hash(@github_state.github_sha)}
          </span>
        </:field>
        <:field :if={@pending_update} label="Pending update">
          <span class="text-info">{@pending_update.label}</span>
        </:field>
        <:field label="Config hash">
          <span :if={@intent && @intent.desired_config_hash} class="font-mono">
            {short_hash(@intent.desired_config_hash)}
          </span>
          <span :if={!@intent || !@intent.desired_config_hash} class="text-base-content/40">—</span>
        </:field>
        <:field label="Reconciler">
          <span :if={@intent && @intent.paused} class="badge badge-warning badge-sm">paused</span>
          <span :if={@intent && !@intent.paused} class="badge badge-success badge-sm">active</span>
          <span :if={!@intent} class="text-base-content/40">no intent</span>
        </:field>
      </.dossier_card>

      <%!-- Current / fallback artifact --%>
      <.dossier_card title={artifact_card_title(@artifact_view)} subtitle="BuildArtifact">
        <:field :if={@artifact_view.artifact} label="Hash">
          <span class="font-mono">{short_hash(@artifact_view.artifact.artifact_hash)}</span>
        </:field>
        <:field :if={@artifact_view.artifact} label="Source ref">
          <span class="font-mono">{short_hash(@artifact_view.artifact.source_ref)}</span>
        </:field>
        <:field :if={@artifact_view.artifact} label="Status">
          <span class={"badge badge-sm " <> artifact_class(@artifact_view.artifact.status)}>
            {@artifact_view.artifact.status}
          </span>
        </:field>
        <:field :if={@artifact_view.artifact} label="On disk">
          <span
            :if={(@artifact_view.artifact.present_on_servers || []) != []}
            class="font-mono text-success/80"
          >
            {Enum.join(@artifact_view.artifact.present_on_servers, ", ")}
          </span>
          <span
            :if={(@artifact_view.artifact.present_on_servers || []) == []}
            class="text-base-content/40"
          >
            none
          </span>
        </:field>
        <:field :if={@artifact_view.artifact} label="Built">
          {@artifact_view.artifact.build_finished_at &&
            Calendar.strftime(@artifact_view.artifact.build_finished_at, "%Y-%m-%d %H:%M")}
          <span class="text-base-content/40 ml-1">
            ({format_time(@artifact_view.artifact.build_finished_at)})
          </span>
        </:field>
        <:field
          :if={deploy_time = deploy_time_for(@artifact_view.artifact, @deployments)}
          label="Deployed"
        >
          {format_time(deploy_time)}
        </:field>
        <:field :if={@artifact_view.artifact && @artifact_view.artifact.size_bytes} label="Size">
          {format_bytes(@artifact_view.artifact.size_bytes)}
        </:field>
        <:field :if={@artifact_view.kind != :match && @artifact_view.kind != :none} label="Note">
          <span class="text-warning text-xs">{artifact_view_note(@artifact_view)}</span>
        </:field>
        <:field :if={@artifact_view.kind == :none} label="Status">
          <span class="text-base-content/40">no artifacts built yet</span>
        </:field>
      </.dossier_card>
    </div>

    <%!-- Replica strip: one card per replica server --%>
    <div class="mb-6">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Replicas</h3>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>
      <div :if={@replica_rows != []} class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <div :for={row <- @replica_rows} class={["cyber-card p-4", row.drift? && "border-error/40"]}>
          <div class="flex items-center justify-between mb-2">
            <div class="flex items-center gap-2">
              <span class={["cyber-status-dot", replica_dot_class(row)]}></span>
              <span class="text-sm font-mono tracking-wider text-primary">{row.server_name}</span>
            </div>
            <span class={"badge badge-sm " <> health_class(row.replica && row.replica.health)}>
              {(row.replica && row.replica.health) || "missing"}
            </span>
          </div>
          <div class="grid grid-cols-2 gap-2 text-xs font-mono">
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Observed</div>
              <div>{short_hash(row.replica && row.replica.observed_version)}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Heartbeat</div>
              <div>{format_time(row.replica && row.replica.last_heartbeat_at)}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Decision</div>
              <div>
                <span
                  :if={row.decision}
                  class={"badge badge-xs " <> decision_class(row.decision.decision)}
                >
                  {row.decision.decision}
                </span>
                <span :if={!row.decision} class="text-base-content/40">—</span>
              </div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Peers</div>
              <div>{(row.replica && length(row.replica.cluster_peers || [])) || 0}</div>
            </div>
          </div>
        </div>
      </div>
      <.empty_state
        :if={@replica_rows == []}
        message="This mission has no desired state yet. Deploy it once to create one."
        icon_name="hero-cpu-chip"
      />
    </div>

    <%!-- Recent reconciler decisions --%>
    <div>
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Recent Activity</h3>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>

      <div :if={@log_findings != []} class="mb-4 space-y-2">
        <p class="text-xs text-warning/80 font-bold tracking-wider uppercase flex items-center gap-1">
          <span>⚠</span> Log Findings
        </p>
        <.link
          :for={f <- @log_findings}
          navigate={~p"/log-analysis/#{f.id}"}
          class="flex items-start gap-3 bg-warning/5 border border-warning/20 rounded-md px-3 py-2 text-xs hover:bg-warning/10 transition-colors"
        >
          <span class="mt-0.5 shrink-0">
            <span :if={f.severity == :critical} class="text-error">●</span>
            <span :if={f.severity == :warning} class="text-warning">●</span>
            <span :if={f.severity == :info} class="text-info">●</span>
          </span>
          <div class="min-w-0">
            <p class="font-medium truncate">{f.message}</p>
            <p class="text-base-content/50 mt-0.5">
              {f.rule_name} · {format_time(f.detected_at)}
            </p>
          </div>
        </.link>
      </div>

      <div :if={@decisions != []} class="cyber-card overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr>
              <th class="uppercase text-xs tracking-wider">Time</th>
              <th class="uppercase text-xs tracking-wider">Server</th>
              <th class="uppercase text-xs tracking-wider">Decision</th>
              <th class="uppercase text-xs tracking-wider">Reason</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={d <- Enum.take(@decisions, 10)}>
              <td class="font-mono text-xs">{format_time(d.inserted_at)}</td>
              <td class="font-mono text-xs">{decision_server_name(d)}</td>
              <td>
                <span class={"badge badge-xs " <> decision_class(d.decision)}>{d.decision}</span>
              </td>
              <td class="text-xs text-base-content/60">{d.reason}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <.empty_state
        :if={@decisions == [] && @log_findings == []}
        message="No activity recorded for this mission"
        icon_name="hero-clock"
      />
    </div>

    <%!-- App Health Telemetry --%>
    <div :if={@app_health && @app_health.metadata != %{}} class="mt-4">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class="text-sm font-bold tracking-wider text-primary uppercase">App Telemetry</h3>
        <span class="flex-1 h-px bg-primary/10"></span>
        <span class={[
          "badge badge-sm font-mono uppercase",
          @app_health.status == :passing && "badge-success",
          @app_health.status == :warning && "badge-warning",
          @app_health.status == :critical && "badge-error"
        ]}>
          {@app_health.status}
        </span>
        <span class="text-xs text-base-content/40 font-mono">
          {@app_health.response_time_ms && "#{@app_health.response_time_ms}ms"}
        </span>
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <%!-- BEAM VM Stats --%>
        <.dossier_card
          :if={@app_health.metadata["vm"]}
          title="BEAM VM"
          subtitle="runtime telemetry"
        >
          <:field label="Uptime">
            {format_uptime(@app_health.metadata["vm"]["uptime_seconds"])}
          </:field>
          <:field label="Processes">
            {format_number(@app_health.metadata["vm"]["process_count"])} / {format_number(
              @app_health.metadata["vm"]["process_limit"]
            )}
          </:field>
          <:field label="Memory">
            {format_memory_map(@app_health.metadata["vm"]["memory_mb"])}
          </:field>
          <:field label="Run Queue">{@app_health.metadata["vm"]["run_queue"]}</:field>
          <:field label="Schedulers">{@app_health.metadata["vm"]["schedulers"]}</:field>
          <:field label="OTP">OTP {@app_health.metadata["vm"]["otp_release"]}</:field>
        </.dossier_card>

        <%!-- Cluster Connectivity --%>
        <.dossier_card
          :if={@app_health.metadata["cluster"]}
          title="Cluster"
          subtitle="node connectivity"
        >
          <:field label="Self">{@app_health.metadata["cluster"]["self"]}</:field>
          <:field label="Connected">
            {length(@app_health.metadata["cluster"]["connected_nodes"] || [])}
            {if ec = @app_health.metadata["cluster"]["expected_count"],
              do: "/ #{ec} expected",
              else: ""}
          </:field>
          <:field
            :if={(@app_health.metadata["cluster"]["missing_nodes"] || []) != []}
            label="Missing"
          >
            <span class="text-error">
              {Enum.join(@app_health.metadata["cluster"]["missing_nodes"], ", ")}
            </span>
          </:field>
          <:field :for={node <- @app_health.metadata["cluster"]["connected_nodes"] || []} label="">
            <span class="text-xs font-mono text-success/70">{node}</span>
          </:field>
        </.dossier_card>

        <%!-- Custom Health Checks --%>
        <.dossier_card
          :if={@app_health.metadata["checks"]}
          title="Health Checks"
          subtitle="application checks"
        >
          <:field :for={{name, check} <- @app_health.metadata["checks"] || %{}} label={name}>
            <span class={[
              "badge badge-xs font-mono uppercase",
              check["status"] == "ok" && "badge-success",
              check["status"] != "ok" && "badge-error"
            ]}>
              {check["status"]}
            </span>
            <span :if={check["message"]} class="text-xs text-error ml-1">
              {check["message"]}
            </span>
          </:field>
        </.dossier_card>

        <%!-- App Info --%>
        <.dossier_card
          :if={@app_health.metadata["app"]}
          title="Application"
          subtitle="release info"
        >
          <:field label="Node">{@app_health.metadata["app"]["node"]}</:field>
          <:field :if={@app_health.metadata["app"]["release"]} label="Release">
            {@app_health.metadata["app"]["release"]}
          </:field>
          <:field :if={@app_health.metadata["app"]["version"]} label="Version">
            {@app_health.metadata["app"]["version"]}
          </:field>
          <:field :if={@app_health.metadata["app"]["pending_upgrade"]} label="Pending Upgrade">
            <span class="badge badge-warning badge-xs">pending</span>
          </:field>
        </.dossier_card>
      </div>
    </div>

    <div
      :if={@app_health == nil}
      class="mt-4 cyber-card p-4 bg-base-200/50 text-center text-sm text-base-content/40 font-mono tracking-wider"
    >
      // No health telemetry acquired — awaiting first health check cycle
    </div>
    """
  end

  attr :artifacts, :list, default: []
  attr :intent, :any, default: nil
  attr :can_deploy, :boolean, default: false
  attr :dependency_snapshot, :any, default: nil

  defp versions_panel(assigns) do
    ~H"""
    <%!-- Toolbar --%>
    <div class="flex items-center justify-between mb-4">
      <p class="text-sm text-base-content/60 tracking-wider">
        {length(@artifacts)} artifact(s) // Pin any <span class="font-mono text-success">:ready</span>
        artifact to make it the desired version. The reconciler converges per replica.
      </p>
      <button
        :if={@can_deploy && Enum.any?(@artifacts, &(&1.status == :ready))}
        class="btn btn-sm btn-primary tracking-wider"
        phx-click="promote_latest"
        data-confirm="Promote the latest ready artifact to desired_version?"
      >
        PROMOTE LATEST GREEN
      </button>
    </div>

    <div :if={@artifacts != []} class="cyber-card overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Hash</th>
            <th class="uppercase text-xs tracking-wider">Source</th>
            <th class="uppercase text-xs tracking-wider">Branch</th>
            <th class="uppercase text-xs tracking-wider">Status</th>
            <th class="uppercase text-xs tracking-wider">On disk</th>
            <th class="uppercase text-xs tracking-wider">Size</th>
            <th class="uppercase text-xs tracking-wider">Built</th>
            <th class="uppercase text-xs tracking-wider"></th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={a <- @artifacts}
            class={[in_use?(@intent, a) && "bg-success/5"]}
          >
            <td class="font-mono text-xs">
              {short_hash(a.artifact_hash)}
              <span :if={in_use?(@intent, a)} class="badge badge-success badge-xs ml-2">
                IN USE
              </span>
            </td>
            <td class="font-mono text-xs">{short_hash(a.source_ref)}</td>
            <td class="font-mono text-xs">{a.source_branch || "—"}</td>
            <td>
              <span class={"badge badge-sm " <> artifact_class(a.status)}>{a.status}</span>
            </td>
            <td>
              <div class="flex gap-1 flex-wrap">
                <span
                  :for={server <- a.present_on_servers || []}
                  class="badge badge-success badge-xs font-mono"
                >
                  {server}
                </span>
                <span
                  :if={(a.present_on_servers || []) == []}
                  class="text-base-content/40 text-xs"
                >
                  none
                </span>
              </div>
            </td>
            <td class="text-xs">{format_bytes(a.size_bytes)}</td>
            <td class="text-xs">
              {a.build_finished_at && Calendar.strftime(a.build_finished_at, "%Y-%m-%d %H:%M")}
              <span class="text-base-content/40 ml-1">({format_time(a.build_finished_at)})</span>
            </td>
            <td>
              <button
                :if={@can_deploy && a.status == :ready && !in_use?(@intent, a)}
                class="btn btn-xs btn-primary tracking-wider"
                phx-click="pin_version"
                phx-value-hash={a.artifact_hash}
                data-confirm={"Pin desired_version to #{String.slice(a.artifact_hash, 0, 12)}? Reconciler converges immediately."}
              >
                PIN
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@artifacts == []}
      message="No builds yet. Push to the mission's branch to start one."
      icon_name="hero-archive-box"
    />

    <%!-- Dependency snapshot --%>
    <div :if={@dependency_snapshot} class="mt-8">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Dependencies</h3>
        <span class="flex-1 h-px bg-primary/10"></span>
        <span class="text-xs text-base-content/40">captured at build time</span>
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <div :if={@dependency_snapshot.elixir_lock} class="cyber-card p-4">
          <h4 class="text-xs font-bold tracking-wider text-secondary uppercase mb-2">Elixir</h4>
          <div class="text-xs text-base-content/60 mb-2">
            {map_size(@dependency_snapshot.elixir_lock)} deps
            <span :if={length(@dependency_snapshot.elixir_direct || []) > 0}>
              · {length(@dependency_snapshot.elixir_direct)} direct
            </span>
          </div>

          <p
            :if={
              @dependency_snapshot.elixir_advisories &&
                map_size(@dependency_snapshot.elixir_advisories) > 0
            }
            class="text-xs text-error mb-1"
          >
            {map_size(@dependency_snapshot.elixir_advisories)} advisory(ies)
          </p>

          <p
            :if={
              @dependency_snapshot.elixir_outdated &&
                map_size(@dependency_snapshot.elixir_outdated) > 0
            }
            class="text-xs text-warning mb-1"
          >
            {map_size(@dependency_snapshot.elixir_outdated)} outdated
          </p>

          <p
            :if={
              (!@dependency_snapshot.elixir_advisories ||
                 map_size(@dependency_snapshot.elixir_advisories) == 0) &&
                (!@dependency_snapshot.elixir_outdated ||
                   map_size(@dependency_snapshot.elixir_outdated) == 0)
            }
            class="text-xs text-success/70"
          >
            All deps up to date, no advisories
          </p>
        </div>

        <div :if={@dependency_snapshot.js_lock} class="cyber-card p-4">
          <h4 class="text-xs font-bold tracking-wider text-secondary uppercase mb-2">JavaScript</h4>
          <div class="text-xs text-base-content/60 mb-2">
            {map_size(@dependency_snapshot.js_lock)} deps
            <span :if={length(@dependency_snapshot.js_direct || []) > 0}>
              · {length(@dependency_snapshot.js_direct)} direct
            </span>
          </div>

          <p
            :if={
              @dependency_snapshot.js_advisories && map_size(@dependency_snapshot.js_advisories) > 0
            }
            class="text-xs text-error mb-1"
          >
            {map_size(@dependency_snapshot.js_advisories)} advisory(ies)
          </p>

          <p
            :if={@dependency_snapshot.js_outdated && map_size(@dependency_snapshot.js_outdated) > 0}
            class="text-xs text-warning mb-1"
          >
            {map_size(@dependency_snapshot.js_outdated)} outdated
          </p>

          <p
            :if={
              (!@dependency_snapshot.js_advisories ||
                 map_size(@dependency_snapshot.js_advisories) == 0) &&
                (!@dependency_snapshot.js_outdated || map_size(@dependency_snapshot.js_outdated) == 0)
            }
            class="text-xs text-success/70"
          >
            All deps up to date, no advisories
          </p>
        </div>
      </div>
    </div>
    """
  end

  attr :replica_rows, :list, default: []
  attr :intent, :any, default: nil

  attr :agents, :list, required: true
  attr :expected, :string, default: nil

  defp host_agents_panel(assigns) do
    ~H"""
    <p class="text-sm text-base-content/60 tracking-wider mb-4">
      The host agent runs on each server, outside the VMs. OpsCenter asks each one
      directly. Pinned release: <span class="font-mono">{@expected || "—"}</span>
    </p>

    <div :if={@agents != []} class="cyber-card overflow-x-auto">
      <table class="table" id="host-agents">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Server</th>
            <th class="uppercase text-xs tracking-wider">Node</th>
            <th class="uppercase text-xs tracking-wider">Connected</th>
            <th class="uppercase text-xs tracking-wider">Version</th>
            <th class="uppercase text-xs tracking-wider">Up</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={a <- @agents} class={!a.connected && "bg-error/10"}>
            <td class="font-mono text-xs">{a.server}</td>
            <td class="font-mono text-xs">{a.node || "—"}</td>
            <td>
              <span class={"badge badge-sm " <> if(a.connected, do: "badge-success", else: "badge-error")}>
                {if a.connected, do: "yes", else: "no"}
              </span>
            </td>
            <td class="font-mono text-xs">
              {a.version || "—"}
              <span :if={a.current == false} class="badge badge-warning badge-xs ml-1">not the pinned release</span>
            </td>
            <td class="text-xs">{agent_uptime(a.uptime_s)}</td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state :if={@agents == []} message="No servers registered" icon_name="hero-server-stack" />
    """
  end

  defp agent_uptime(nil), do: "—"
  defp agent_uptime(s) when s >= 86_400, do: "#{div(s, 86_400)}d #{div(rem(s, 86_400), 3600)}h"
  defp agent_uptime(s) when s >= 3600, do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
  defp agent_uptime(s), do: "#{div(s, 60)}m"

  defp replicas_panel(assigns) do
    ~H"""
    <p class="text-sm text-base-content/60 tracking-wider mb-4">
      <span :if={@intent}>
        Desired: <span class="font-mono">{short_hash(@intent.desired_version)}</span>
        // Replicas: {Enum.join(@intent.replica_servers || [], ", ")}
      </span>
      <span :if={!@intent} class="text-base-content/40">
        No ProjectIntent registered for this mission.
      </span>
    </p>

    <div :if={@replica_rows != []} class="cyber-card overflow-x-auto">
      <table class="table">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Server</th>
            <th class="uppercase text-xs tracking-wider">VM</th>
            <th class="uppercase text-xs tracking-wider">Observed Version</th>
            <th class="uppercase text-xs tracking-wider">Config Hash</th>
            <th class="uppercase text-xs tracking-wider">Health</th>
            <th class="uppercase text-xs tracking-wider">Heartbeat</th>
            <th class="uppercase text-xs tracking-wider">Peers</th>
            <th class="uppercase text-xs tracking-wider">Decision</th>
            <th class="uppercase text-xs tracking-wider">Δ</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @replica_rows} class={row.drift? && "bg-error/10"}>
            <td class="font-mono text-xs">{row.server_name}</td>
            <td class="font-mono text-xs">{(row.replica && row.replica.vm_name) || "—"}</td>
            <td class="font-mono text-xs">
              {short_hash(row.replica && row.replica.observed_version)}
            </td>
            <td class="font-mono text-xs">
              {short_hash(row.replica && row.replica.observed_config_hash)}
            </td>
            <td>
              <span class={"badge badge-sm " <> health_class(row.replica && row.replica.health)}>
                {(row.replica && row.replica.health) || "missing"}
              </span>
            </td>
            <td class="text-xs">{format_time(row.replica && row.replica.last_heartbeat_at)}</td>
            <td class="text-xs">{(row.replica && length(row.replica.cluster_peers || [])) || 0}</td>
            <td>
              <span
                :if={row.decision}
                class={"badge badge-xs " <> decision_class(row.decision.decision)}
                title={row.decision.reason}
              >
                {row.decision.decision}
              </span>
              <span :if={!row.decision} class="text-base-content/40 text-xs">—</span>
            </td>
            <td>
              <span :if={row.paused?} class="badge badge-warning badge-xs">paused</span>
              <span :if={!row.paused? && row.drift?} class="badge badge-error badge-xs">drift</span>
              <span :if={!row.paused? && !row.drift?} class="badge badge-success badge-xs">ok</span>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@replica_rows == []}
      message="No servers are chosen for this mission. Pick them under Settings."
      icon_name="hero-cpu-chip"
    />
    """
  end

  defp deploy_time_for(_artifact, []), do: nil

  defp deploy_time_for(artifact, deployments) do
    deployment = Enum.find(deployments, &(&1.version == artifact.artifact_hash))
    deployment && deployment.started_at
  end

  defp in_use?(nil, _artifact), do: false
  defp in_use?(intent, artifact), do: intent.desired_version == artifact.artifact_hash

  attr :bindings, :list, default: []
  attr :intent, :any, default: nil
  attr :replica_rows, :list, default: []

  defp config_panel(assigns) do
    ~H"""
    <div class="grid grid-cols-1 md:grid-cols-3 gap-4 mb-6">
      <.dossier_card title="Desired Config" subtitle="hash + propagation">
        <:field label="Desired hash">
          <span :if={@intent && @intent.desired_config_hash} class="font-mono">
            {short_hash(@intent.desired_config_hash)}
          </span>
          <span :if={!@intent || !@intent.desired_config_hash} class="text-base-content/40">—</span>
        </:field>
        <:field label="Bindings">{length(@bindings)} active</:field>
        <:field label="Reconciler">
          <span :if={@intent && @intent.paused} class="badge badge-warning badge-sm">paused</span>
          <span :if={@intent && !@intent.paused} class="badge badge-success badge-sm">active</span>
          <span :if={!@intent} class="text-base-content/40">no intent</span>
        </:field>
      </.dossier_card>

      <.dossier_card title="Per-replica State" subtitle="observed_config_hash">
        <:field :for={row <- @replica_rows} label={row.server_name}>
          <span
            :if={row.replica && row.replica.observed_config_hash}
            class={[
              "font-mono",
              config_hash_class(@intent, row.replica)
            ]}
          >
            {short_hash(row.replica.observed_config_hash)}
          </span>
          <span :if={!row.replica || !row.replica.observed_config_hash} class="text-base-content/40">
            —
          </span>
        </:field>
      </.dossier_card>
    </div>

    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Bindings</h3>
      <span class="flex-1 h-px bg-primary/10"></span>
      <span class="text-xs text-base-content/40 tracking-wider">
        Edit via Crypto Keys (admin)
      </span>
    </div>

    <div :if={@bindings != []} class="cyber-card overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Env Var</th>
            <th class="uppercase text-xs tracking-wider">Service</th>
            <th class="uppercase text-xs tracking-wider">Secret Key</th>
            <th class="uppercase text-xs tracking-wider">Description</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={b <- @bindings}>
            <td class="font-mono text-xs">{b.env_var_name}</td>
            <td class="font-mono text-xs">{b.secret_service}</td>
            <td class="font-mono text-xs">{b.secret_key}</td>
            <td class="text-xs text-base-content/60">{b.description || "—"}</td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@bindings == []}
      message="No bindings configured for this mission"
      icon_name="hero-key"
    />
    """
  end

  attr :events, :list, default: []

  defp activity_panel(assigns) do
    ~H"""
    <p class="text-sm text-base-content/60 tracking-wider mb-4">
      Reconciler decisions + deployment history, most recent first.
    </p>

    <div :if={@events != []} class="cyber-card overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Time</th>
            <th class="uppercase text-xs tracking-wider">Kind</th>
            <th class="uppercase text-xs tracking-wider">Event</th>
            <th class="uppercase text-xs tracking-wider">Target</th>
            <th class="uppercase text-xs tracking-wider">Detail</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={e <- @events}>
            <td class="font-mono text-xs whitespace-nowrap">{format_time(e.at)}</td>
            <td>
              <span class={"badge badge-xs " <> kind_class(e.kind)}>{e.kind}</span>
            </td>
            <td class="text-xs">
              <span class={"font-mono " <> tone_class(e.tone)}>{e.title}</span>
            </td>
            <td class="font-mono text-xs">{e.subtitle}</td>
            <td class="text-xs text-base-content/60">{e.detail}</td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@events == []}
      message="No activity recorded for this mission"
      icon_name="hero-clock"
    />
    """
  end

  attr :project, :any, required: true
  attr :deployments, :list, default: []
  attr :pipeline_build_queue, :list, default: []
  attr :pipeline_active_build, :any, default: nil
  attr :pipeline_errors, :list, default: []
  attr :pipeline_errors_loading, :boolean, default: false
  attr :pipeline_errors_error, :string, default: nil

  defp pipeline_panel(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Active build — B-067 --%>
      <div
        :if={@pipeline_active_build}
        id="pipeline-active-build"
        phx-hook="ScrollIntoView"
        class="border border-warning/30 rounded-lg p-4 bg-warning/5"
      >
        <div class="flex items-center gap-2 mb-3">
          <span class="text-primary/40 text-xs font-bold">//</span>
          <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Active Build</h3>
          <span class="flex-1 h-px bg-primary/10"></span>
          <span class="badge badge-warning badge-sm font-mono">
            {@pipeline_active_build.current_step || "building"}
          </span>
        </div>

        <div
          :if={@pipeline_active_build.current_step}
          class="flex items-center gap-2 text-xs font-mono"
        >
          <span class="badge badge-success badge-xs">✓</span>
          <span class="text-base-content/60">completed steps</span>
          <span class="text-base-content/30">·</span>
          <span class="badge badge-warning badge-xs animate-pulse">●</span>
          <span class="text-warning">{@pipeline_active_build.current_step}</span>
        </div>

        <div
          :if={@pipeline_active_build.log_tail && @pipeline_active_build.log_tail != []}
          class="mt-3"
        >
          <pre
            id="build-log-tail"
            phx-hook="ScrollBottom"
            class="text-xs font-mono text-base-content/60 max-h-48 overflow-y-auto bg-base-300/50 rounded p-2 whitespace-pre-wrap"
          >{Enum.take(@pipeline_active_build.log_tail, -50) |> Enum.join("\n")}</pre>
        </div>
      </div>

      <%!-- BUILD PIPELINE — recent build attempts --%>
      <section>
        <div class="flex items-center gap-2 mb-3">
          <span class="text-primary/40 text-xs font-bold">//</span>
          <h3 class="text-sm font-bold tracking-wider uppercase text-primary">Build Pipeline</h3>
          <span class="text-xs text-base-content/40 tracking-wider">recent build attempts</span>
          <span class="flex-1 h-px bg-primary/10"></span>
          <span class="badge badge-sm font-mono">{length(@pipeline_build_queue)} entries</span>
        </div>

        <.empty_state
          :if={@pipeline_build_queue == []}
          message="No build attempts recorded for this mission"
          icon_name="hero-wrench-screwdriver"
        />

        <div :if={@pipeline_build_queue != []} class="overflow-x-auto">
          <table class="table table-xs table-zebra w-full font-mono">
            <thead>
              <tr>
                <th class="w-36 uppercase text-xs tracking-wider">When</th>
                <th class="w-24 uppercase text-xs tracking-wider">Branch</th>
                <th class="w-20 uppercase text-xs tracking-wider">SHA</th>
                <th class="w-20 uppercase text-xs tracking-wider">Status</th>
                <th class="uppercase text-xs tracking-wider">Error</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={bq <- @pipeline_build_queue} class="hover">
                <td class="text-xs text-base-content/60 whitespace-nowrap">
                  {(bq.inserted_at && Calendar.strftime(bq.inserted_at, "%m-%d %H:%M")) || "—"}
                </td>
                <td class="text-xs truncate max-w-[6rem]" title={bq.source_branch}>
                  {bq.source_branch || "—"}
                </td>
                <td class="text-xs font-mono">
                  {bq.source_ref && String.slice(bq.source_ref, 0, 10)}
                </td>
                <td>
                  <span class={[
                    "badge badge-xs font-mono uppercase",
                    bq.status == :done && "badge-success",
                    bq.status == :failed && "badge-error",
                    bq.status == :building && "badge-warning",
                    bq.status == :queued && "badge-info",
                    bq.status == :cancelled && superseded?(bq) && "badge-ghost badge-outline",
                    bq.status == :cancelled && !superseded?(bq) && "badge-ghost"
                  ]}>
                    {if superseded?(bq), do: "superseded", else: bq.status}
                  </span>
                </td>
                <td class="text-xs text-base-content/40 max-w-xl truncate" title={bq.error_message}>
                  {if superseded?(bq), do: bq.error_message, else: ""}
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <%!-- DEPLOY PIPELINE — recent strike ops with errors surfaced --%>
      <section>
        <div class="flex items-center gap-2 mb-3">
          <span class="text-primary/40 text-xs font-bold">//</span>
          <h3 class="text-sm font-bold tracking-wider uppercase text-primary">Deploy Pipeline</h3>
          <span class="text-xs text-base-content/40 tracking-wider">strike op outcomes</span>
          <span class="flex-1 h-px bg-primary/10"></span>
        </div>

        <.empty_state
          :if={@deployments == []}
          message="No strike ops recorded for this mission"
          icon_name="hero-rocket-launch"
        />

        <div :if={@deployments != []} class="space-y-2">
          <div
            :for={d <- Enum.take(@deployments, 15)}
            class={[
              "cyber-card p-3 flex items-start gap-3",
              d.status == :failed && "border-error/30"
            ]}
          >
            <div class="shrink-0 mt-0.5">
              <span class={[
                "badge badge-sm font-mono uppercase",
                d.status == :completed && "badge-success",
                d.status == :failed && "badge-error",
                d.status == :deploying && "badge-warning",
                d.status == :building && "badge-info",
                d.status == :pending && "badge-ghost",
                d.status == :rolled_back && "badge-warning badge-outline"
              ]}>
                {d.status}
              </span>
            </div>
            <div class="flex-1 min-w-0">
              <div class="flex items-center gap-3 mb-1">
                <span class="font-mono text-xs text-primary/80 font-bold">
                  {d.version && String.slice(d.version, 0, 12)}
                </span>
                <span class="text-xs text-base-content/40">
                  {(d.started_at && Calendar.strftime(d.started_at, "%Y-%m-%d %H:%M")) || "—"}
                </span>
                <span :if={d.triggered_by} class="text-xs text-base-content/40">
                  via {d.triggered_by}
                </span>
                <span :if={d.duration_seconds} class="text-xs text-base-content/40">
                  {d.duration_seconds}s
                </span>
              </div>
              <div
                :if={d.error_message}
                class="text-xs text-error/80 font-mono bg-error/5 rounded px-2 py-1 break-all"
              >
                {d.error_message}
              </div>
            </div>
            <.link navigate={"/deployments/#{d.id}"} class="btn btn-ghost btn-xs shrink-0">
              <.icon name="hero-arrow-top-right-on-square" class="size-3" />
            </.link>
          </div>
        </div>
      </section>

      <%!-- RUNTIME ERRORS — error/warning logs from VictoriaLogs --%>
      <section>
        <div class="flex items-center gap-2 mb-3">
          <span class="text-primary/40 text-xs font-bold">//</span>
          <h3 class="text-sm font-bold tracking-wider uppercase text-primary">Runtime Errors</h3>
          <span class="text-xs text-base-content/40 tracking-wider">
            errors & warnings (last 6h)
          </span>
          <span class="flex-1 h-px bg-primary/10"></span>
          <button
            class="btn btn-ghost btn-xs tracking-wider"
            phx-click="reload_pipeline_errors"
          >
            <.icon name="hero-arrow-path" class="size-3" /> RELOAD
          </button>
        </div>

        <div :if={@pipeline_errors_loading} class="flex justify-center py-6">
          <span class="loading loading-spinner loading-md text-primary"></span>
        </div>

        <div :if={@pipeline_errors_error} class="alert alert-error text-sm tracking-wider">
          <.icon name="hero-exclamation-triangle" class="size-4" />
          <span>VICTORIALOGS OFFLINE // {@pipeline_errors_error}</span>
        </div>

        <.empty_state
          :if={!@pipeline_errors_loading && !@pipeline_errors_error && @pipeline_errors == []}
          message="No errors or warnings recorded in the last 6 hours — app looks healthy"
          icon_name="hero-check-circle"
        />

        <div
          :if={!@pipeline_errors_loading && @pipeline_errors != []}
          class="overflow-x-auto"
        >
          <div class="text-xs text-base-content/50 mb-1 tracking-wider">
            {length(@pipeline_errors)} error/warning intercepts
          </div>
          <table class="table table-xs table-zebra w-full font-mono">
            <thead>
              <tr>
                <th class="w-24 uppercase text-xs tracking-wider">Time</th>
                <th class="w-16 uppercase text-xs tracking-wider">Level</th>
                <th class="w-20 uppercase text-xs tracking-wider">Host</th>
                <th class="uppercase text-xs tracking-wider">Message</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={log <- @pipeline_errors} class="hover">
                <td class="whitespace-nowrap text-xs">{sigint_format_time(log["_time"])}</td>
                <td>
                  <span class={sigint_level_badge_class(log["level"])}>{log["level"]}</span>
                </td>
                <td class="text-xs">{log["host"] || "—"}</td>
                <td class="text-xs max-w-lg truncate" title={log["_msg"]}>
                  {log["_msg"]}
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>
    </div>
    """
  end

  @doc false
  # B-30: platform admins only; platform projects stay locked (ProtectSystemProject).
  def source_editable?(%{platform_role: :admin}, %{system: system}), do: system != true
  def source_editable?(_user, _project), do: false

  attr :project, :any, required: true
  attr :review, :any, default: nil
  attr :error, :string, default: nil

  defp source_panel(assigns) do
    ~H"""
    <div class="cyber-card p-4 mb-6">
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-1">// Source</h3>
      <p class="text-xs text-base-content/60 mb-3">
        Where builds come from. Platform admins only; confirming asks for a fresh two-factor code.
      </p>
      <.form :if={!@review} id="repo-form" for={%{}} as={:source} phx-submit="review_repo">
        <div class="grid grid-cols-1 md:grid-cols-3 gap-4 [&>.form-control]:min-w-0">
          <div class="form-control md:col-span-2">
            <label class="label" for="source_repo">
              <span class="label-text text-xs tracking-wider uppercase">Repo</span>
            </label>
            <input
              id="source_repo"
              type="text"
              name="source[repo]"
              value={@project.repo}
              autocomplete="off"
              class="input input-bordered input-sm font-mono"
            />
          </div>
          <div class="form-control">
            <label class="label" for="source_branch">
              <span class="label-text text-xs tracking-wider uppercase">Branch</span>
            </label>
            <input
              id="source_branch"
              type="text"
              name="source[branch]"
              value={@project.branch}
              autocomplete="off"
              class="input input-bordered input-sm font-mono"
            />
          </div>
        </div>
        <p :if={@error} class="text-error text-xs mt-2">{@error}</p>
        <button type="submit" class="btn btn-sm btn-outline mt-3 tracking-wider">REVIEW</button>
      </.form>

      <div :if={@review} id="repo-review" class="text-sm space-y-2">
        <div class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 font-mono text-xs">
          <span class="text-base-content/60">from</span>
          <span>{@project.repo} @ {@project.branch}</span>
          <span class="text-base-content/60">to</span>
          <span>{@review.repo} @ {@review.branch}</span>
        </div>
        <p class="text-xs">
          Saving does not deploy: the running version stays. The next push or build deploys
          code from the new address, with this project's secrets and database.
        </p>
        <p :if={@error} class="text-error text-xs">{@error}</p>
        <div class="flex gap-2">
          <button
            id="repo-confirm"
            phx-click="confirm_repo"
            class="btn btn-sm btn-warning tracking-wider"
          >
            CONFIRM
          </button>
          <button phx-click="cancel_repo" class="btn btn-sm btn-ghost tracking-wider">CANCEL</button>
        </div>
      </div>
    </div>
    """
  end

  attr :project, :any, required: true
  attr :members, :list, default: []
  attr :can_manage, :boolean, default: false
  attr :show_add_member, :boolean, default: false
  attr :show_edit_config, :boolean, default: false
  attr :discord_webhook_configured?, :boolean, default: false
  attr :all_users, :list, default: []
  attr :available_users, :list, default: []
  attr :provisioning, :boolean, default: false
  attr :provision_log, :list, default: []

  defp settings_panel(assigns) do
    ~H"""
    <%!-- Provisioning alert / button --%>
    <div
      :if={!@project.provisioned && !@provisioning}
      class="alert alert-warning mb-4 tracking-wider text-sm"
    >
      <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
      <span>NOT PROVISIONED // Target servers not configured for this mission</span>
      <button phx-click="provision" class="btn btn-sm btn-warning ml-auto tracking-wider">
        PROVISION NOW
      </button>
    </div>

    <div :if={@provisioning} class="alert alert-info mb-4 tracking-wider text-sm">
      <.icon name="hero-arrow-path" class="size-4 shrink-0 animate-spin" />
      <span>PROVISIONING IN PROGRESS...</span>
    </div>

    <div :if={@provisioning && @provision_log != []} class="cyber-card p-4 mb-4">
      <pre class="text-xs font-mono text-base-content/60 max-h-48 overflow-y-auto whitespace-pre-wrap"><%= Enum.join(@provision_log, "") %></pre>
    </div>

    <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-6">
      <.dossier_card title="Compute" subtitle="resource allocation">
        <:field label="Memory">{@project.memory_mb} MB</:field>
        <:field label="Disk">{@project.disk_size_mb} MB</:field>
        <:field label="CPU Units">{@project.cpu_units}</:field>
        <:field label="Replicas">
          {Enum.join(@project.target_servers || [], ", ")}
        </:field>
        <:field label="Port">{@project.port}</:field>
      </.dossier_card>

      <.dossier_card title="Deployment" subtitle="release pipeline">
        <:field label="Strategy">{@project.deploy_strategy}</:field>
        <:field label="Branch">{@project.branch}</:field>
        <:field label="Health Path">{@project.health_path}</:field>
        <:field label="Datastore">{@project.database_name}</:field>
      </.dossier_card>
    </div>

    <%!-- Edit config button (admin only) --%>
    <div :if={@can_manage && !@show_edit_config} class="flex gap-2 mb-6">
      <button phx-click="show_edit_config" class="btn btn-primary btn-sm tracking-wider">
        <.icon name="hero-pencil-square" class="size-4" /> EDIT CONFIG
      </button>
    </div>

    <%!-- Config edit form --%>
    <div :if={@can_manage && @show_edit_config} class="cyber-card p-4 mb-6">
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-4">
        // Edit Mission Config
      </h3>
      <.form for={%{}} as={:config} phx-submit="update_config">
        <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-4 [&>.form-control]:min-w-0">
          <%!-- B-67: display name only; saved through rename_project. --%>
          <div class="form-control">
            <label class="label" for="config-name">
              <span class="label-text uppercase text-xs tracking-wider">Name</span>
            </label>
            <input
              type="text"
              id="config-name"
              name="config[name]"
              value={@project.name}
              class="input input-bordered input-sm"
              maxlength={Project.name_max_length()}
              required
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Memory (MB)</span>
            </label>
            <input
              type="number"
              name="config[memory_mb]"
              value={@project.memory_mb}
              class="input input-bordered input-sm"
              min="128"
              max="8192"
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Disk (MB)</span>
            </label>
            <input
              type="number"
              name="config[disk_size_mb]"
              value={@project.disk_size_mb || 4096}
              class="input input-bordered input-sm"
              min="512"
              max="16384"
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">CPU Units</span>
            </label>
            <input
              type="number"
              name="config[cpu_units]"
              value={@project.cpu_units}
              class="input input-bordered input-sm"
              min="1"
              max="8"
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Target Servers</span>
            </label>
            <%!-- B-5396: say why there is nothing to tick. --%>
            <p
              :if={OpsCenter.Infrastructure.FirecrackerManager.configured_servers() == []}
              id="target-servers-none"
              class="text-xs text-base-content/60"
            >
              No server with a host agent is configured for this OpsCenter, so there is nothing to choose here. The current setting is kept.
            </p>
            <div class="flex flex-col gap-1">
              <label
                :for={server <- OpsCenter.Infrastructure.FirecrackerManager.configured_servers()}
                class="label cursor-pointer justify-start gap-2"
              >
                <input
                  type="checkbox"
                  name="config[target_servers][]"
                  value={server}
                  checked={server in (@project.target_servers || [])}
                  class="checkbox checkbox-primary checkbox-sm"
                />
                <span class="label-text font-mono text-sm">{server}</span>
              </label>
            </div>
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Port</span>
            </label>
            <input
              type="number"
              name="config[port]"
              value={@project.port}
              class="input input-bordered input-sm font-mono"
              min="1024"
              max="65535"
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Health Path</span>
            </label>
            <input
              type="text"
              name="config[health_path]"
              value={@project.health_path}
              class="input input-bordered input-sm font-mono"
              pattern="/\S*"
              title="Starts with / and contains no spaces."
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Deploy Strategy</span>
            </label>
            <select name="config[deploy_strategy]" class="select select-bordered select-sm">
              <option value="self_deploy" selected={@project.deploy_strategy == :self_deploy}>
                Self Deploy
              </option>
              <option value="rolling" selected={@project.deploy_strategy == :rolling}>Rolling</option>
              <option value="hot_upgrade" selected={@project.deploy_strategy == :hot_upgrade}>
                Hot Upgrade
              </option>
            </select>
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Playbook</span>
            </label>
            <select name="config[playbook]" class="select select-bordered select-sm font-mono">
              <option value="deploy-project.yml" selected={@project.playbook == "deploy-project.yml"}>
                deploy-project.yml
              </option>
              <option value="self-deploy.yml" selected={@project.playbook == "self-deploy.yml"}>
                self-deploy.yml
              </option>
            </select>
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Release Name</span>
            </label>
            <input
              type="text"
              name="config[release_name]"
              value={@project.release_name || ""}
              placeholder={@project.slug}
              class="input input-bordered input-sm font-mono"
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Release Module</span>
            </label>
            <input
              type="text"
              name="config[release_module]"
              value={@project.release_module || ""}
              placeholder={
                OpsCenter.Helpers.derive_release_module(@project.release_name || @project.slug)
              }
              class="input input-bordered input-sm font-mono"
            />
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Primary Domain</span>
            </label>
            <input
              type="text"
              name="config[domain]"
              value={@project.domain}
              class="input input-bordered input-sm font-mono"
            />
          </div>
          <div class="form-control lg:col-span-2">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Webhook URL (Discord or Slack)</span>
            </label>
            <input
              type="url"
              name="config[discord_webhook_url]"
              value=""
              autocomplete="off"
              placeholder={
                if @discord_webhook_configured?,
                  do: "•••• set (stored encrypted) — leave blank to keep",
                  else: "https://discord.com/api/webhooks/... or https://hooks.slack.com/services/..."
              }
              class="input input-bordered input-sm font-mono"
            />
            <label
              :if={@discord_webhook_configured?}
              class="label cursor-pointer justify-start gap-2"
            >
              <input
                type="checkbox"
                name="config[discord_webhook_clear]"
                value="true"
                class="checkbox checkbox-xs"
              />
              <span class="label-text text-xs">Remove the webhook</span>
            </label>
          </div>
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Mission Group</span>
            </label>
            <input
              type="text"
              name="config[mission_group]"
              value={@project.mission_group || ""}
              placeholder="product family slug (e.g. app_a)"
              class="input input-bordered input-sm font-mono"
            />
          </div>
          <div class="form-control md:col-span-2 lg:col-span-3">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Additional Domains</span>
            </label>
            <textarea
              name="config[domains]"
              class="textarea textarea-bordered textarea-sm font-mono"
              rows="2"
              placeholder={"Additional domains (one per line)\nPrimary domain: #{@project.domain}"}
            >{Enum.join(@project.domains || [], "\n")}</textarea>
          </div>
        </div>
        <div class="flex justify-end gap-2 mt-4">
          <button
            type="button"
            class="btn btn-ghost btn-sm tracking-wider"
            phx-click="cancel_edit_config"
          >
            CANCEL
          </button>
          <button type="submit" class="btn btn-primary btn-sm tracking-wider">SAVE CONFIG</button>
        </div>
      </.form>
    </div>

    <%!-- Operators / membership --%>
    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Operators</h3>
      <span class="flex-1 h-px bg-primary/10"></span>
      <button
        :if={@can_manage && @available_users != []}
        class="btn btn-primary btn-xs tracking-wider"
        phx-click="show_add_member"
      >
        <.icon name="hero-user-plus" class="size-3" /> ADD OPERATOR
      </button>
    </div>

    <%!-- Add member form --%>
    <div :if={@can_manage && @show_add_member} class="cyber-card p-0 mb-6">
      <div class="p-4">
        <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">// Assign Operator</h3>
        <.form for={%{}} as={:member} phx-submit="add_member" class="mt-3">
          <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
            <div class="form-control md:col-span-2">
              <label class="label">
                <span class="label-text uppercase text-xs tracking-wider">Operator</span>
              </label>
              <select name="member[user_id]" class="select select-bordered select-sm" required>
                <option value="" disabled selected>Select an operator...</option>
                <option :for={u <- @available_users} value={u.id}>{u.email}</option>
              </select>
            </div>
            <div class="form-control">
              <label class="label">
                <span class="label-text uppercase text-xs tracking-wider">Clearance</span>
              </label>
              <select name="member[role]" class="select select-bordered select-sm">
                <option value="viewer">Viewer</option>
                <option value="member" selected>Member</option>
                <option value="admin">Admin</option>
                <option value="owner">Owner</option>
              </select>
            </div>
          </div>
          <label :if={@project.mission_group} class="label cursor-pointer justify-start gap-2 mt-2">
            <input
              type="checkbox"
              name="member[whole_group]"
              value="true"
              class="checkbox checkbox-sm"
            />
            <span class="label-text text-xs">
              Assign to the whole <span class="font-mono text-primary">{@project.mission_group}</span>
              family (all its missions)
            </span>
          </label>
          <div class="flex justify-end gap-2 mt-4">
            <button
              type="button"
              class="btn btn-ghost btn-sm tracking-wider"
              phx-click="cancel_add_member"
            >
              CANCEL
            </button>
            <button type="submit" class="btn btn-primary btn-sm tracking-wider">
              ASSIGN OPERATOR
            </button>
          </div>
        </.form>
      </div>
    </div>

    <%!-- Members table --%>
    <div :if={@members != []} class="cyber-card overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Operator</th>
            <th class="uppercase text-xs tracking-wider">Clearance</th>
            <th class="uppercase text-xs tracking-wider">Assigned</th>
            <th :if={@can_manage} class="uppercase text-xs tracking-wider">Actions</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{m, u} <- @members}>
            <td class="font-mono text-xs">{u.email}</td>
            <td>
              <span class={[
                "badge badge-xs uppercase tracking-wider",
                m.role == :owner && "badge-primary",
                m.role == :admin && "badge-secondary",
                m.role == :member && "badge-ghost",
                m.role == :viewer && "badge-ghost badge-outline"
              ]}>
                {m.role}
              </span>
            </td>
            <td class="font-mono text-xs">{format_time(m.inserted_at)}</td>
            <td :if={@can_manage}>
              <div class="flex gap-1 items-center">
                <form
                  id={"member-role-form-#{m.id}"}
                  phx-change="change_member_role"
                  class="flex items-center"
                >
                  <input type="hidden" name="membership_id" value={m.id} />
                  <select class="select select-bordered select-xs" name="role">
                    <option
                      :for={r <- [:owner, :admin, :member, :viewer]}
                      value={r}
                      selected={m.role == r}
                    >
                      {r}
                    </option>
                  </select>
                </form>
                <button
                  class="btn btn-xs btn-ghost text-error tracking-wider"
                  phx-click="remove_member"
                  phx-value-id={m.id}
                  data-confirm="Remove this operator from the mission?"
                >
                  REMOVE
                </button>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@members == []}
      message="No operators assigned to this mission"
      icon_name="hero-users"
    />

    <%!-- Decommission --%>
    <div :if={@can_manage and not @project.system} class="mt-8 pt-6 border-t border-base-content/10">
      <div class="flex items-center justify-between">
        <div>
          <p class="text-sm font-bold tracking-wider text-error/80 uppercase">Danger Zone</p>
          <p class="text-xs text-base-content/40">Irreversibly decommission this mission</p>
        </div>
        <button
          class="btn btn-outline btn-error btn-sm tracking-wider"
          phx-click="delete_mission"
          data-confirm="Are you sure you want to decommission this mission? This action cannot be undone."
        >
          <.icon name="hero-trash" class="size-4" /> DECOMMISSION
        </button>
      </div>
    </div>
    """
  end

  attr :database, :any, default: nil
  attr :project, :any, required: true

  defp database_panel(assigns) do
    ~H"""
    <p class="text-sm text-base-content/60 tracking-wider mb-4">
      Per-mission Postgres view. Sourced from `OpsCenter.Domain.Database` (refreshed
      by the `DatabaseMonitor` Oban job every minute).
    </p>

    <div :if={@database} class="grid grid-cols-1 md:grid-cols-3 gap-4 mb-6">
      <.dossier_card title="Identity" subtitle="logical database">
        <:field label="Name">{@database.name}</:field>
        <:field label="Owner">{@database.owner || "—"}</:field>
        <:field label="Status">
          <span class={"badge badge-sm " <> db_status_class(@database.status)}>
            {@database.status}
          </span>
        </:field>
      </.dossier_card>

      <.dossier_card title="Capacity" subtitle="resource usage">
        <:field label="Size">{db_size(@database.size_mb)}</:field>
        <:field label="Connections">{@database.connection_count || 0}</:field>
        <:field label="Replication lag">
          <span :if={@database.replication_lag_seconds}>
            {@database.replication_lag_seconds}s
          </span>
          <span :if={!@database.replication_lag_seconds} class="text-base-content/40">—</span>
        </:field>
      </.dossier_card>

      <.dossier_card title="Backups" subtitle="last successful">
        <:field label="Last backup">{format_time(@database.last_backup_at)}</:field>
      </.dossier_card>
    </div>

    <.empty_state
      :if={!@database}
      message={"No database registered for #{@project.database_name || @project.slug}"}
      icon_name="hero-circle-stack"
    />
    """

    # ── Formatters ───────────────────────────────────────────────────────
  end

  attr :project, :any, required: true
  attr :replica_rows, :list, default: []

  defp domains_panel(assigns) do
    ~H"""
    <p class="text-sm text-base-content/60 tracking-wider mb-4">
      Domains routed to this mission and the replicas HAProxy backends are derived from.
    </p>

    <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-6">
      <.dossier_card title="Routing" subtitle="HAProxy frontends">
        <:field label="Primary">{@project.domain || "—"}</:field>
        <:field
          :for={d <- @project.domains || []}
          label="Alias"
        >
          {d}
        </:field>
        <:field :if={(@project.domains || []) == []} label="Aliases">
          <span class="text-base-content/40">none</span>
        </:field>
      </.dossier_card>

      <.dossier_card title="Reachability" subtitle="origin port">
        <:field label="Port">{@project.port}</:field>
        <:field label="Health path">{@project.health_path}</:field>
        <:field label="VM IP">{@project.vm_ip || "—"}</:field>
      </.dossier_card>
    </div>

    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h3 class="text-sm font-bold tracking-wider text-primary uppercase">Backend Pool</h3>
      <span class="flex-1 h-px bg-primary/10"></span>
      <span class="text-xs text-base-content/40 tracking-wider">
        Derived from ReplicaState.health
      </span>
    </div>

    <div :if={@replica_rows != []} class="cyber-card overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Server</th>
            <th class="uppercase text-xs tracking-wider">VM</th>
            <th class="uppercase text-xs tracking-wider">Health</th>
            <th class="uppercase text-xs tracking-wider">Routable</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @replica_rows}>
            <td class="font-mono text-xs">{row.server_name}</td>
            <td class="font-mono text-xs">{(row.replica && row.replica.vm_name) || "—"}</td>
            <td>
              <span class={"badge badge-sm " <> health_class(row.replica && row.replica.health)}>
                {(row.replica && row.replica.health) || "missing"}
              </span>
            </td>
            <td>
              <span :if={routable?(row)} class="badge badge-success badge-xs">in pool</span>
              <span :if={!routable?(row)} class="badge badge-error badge-xs">out</span>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@replica_rows == []}
      message="No backend pool — ProjectIntent has no replicas"
      icon_name="hero-globe-alt"
    />
    """

    # ── SIGINT (log viewer) ───────────────────────────────────────────
  end

  defp routable?(%{replica: %{health: :ok}}), do: true
  defp routable?(_), do: false

  defp db_status_class(:online), do: "badge-success"
  defp db_status_class(:degraded), do: "badge-warning"
  defp db_status_class(:offline), do: "badge-error"
  defp db_status_class(_), do: "badge-ghost"

  defp db_size(nil), do: "—"
  defp db_size(mb) when mb >= 1024, do: "#{Float.round(mb / 1024, 1)} GB"
  defp db_size(mb), do: "#{mb} MB"

  defp config_hash_class(nil, _replica), do: "text-base-content/60"

  defp config_hash_class(intent, replica) do
    cond do
      is_nil(replica) -> "text-base-content/40"
      replica.observed_config_hash == intent.desired_config_hash -> "text-success/80"
      true -> "text-error/80"
    end
  end

  defp kind_class(:decision), do: "badge-info"
  defp kind_class(:deployment), do: "badge-warning"
  defp kind_class(:finding), do: "badge-error"
  defp kind_class(_), do: "badge-ghost"

  defp tone_class(:ok), do: "text-success/80"
  defp tone_class(:warn), do: "text-warning"
  defp tone_class(:error), do: "text-error"
  defp tone_class(:info), do: "text-info"
  defp tone_class(_), do: "text-base-content/60"

  defp short_hash(nil), do: "—"
  defp short_hash(s) when is_binary(s), do: String.slice(s, 0, 12)

  defp format_time(nil), do: "—"

  defp format_time(%DateTime{} = dt) do
    seconds_ago = DateTime.diff(DateTime.utc_now(), dt)

    cond do
      seconds_ago < 60 -> "#{seconds_ago}s ago"
      seconds_ago < 3600 -> "#{div(seconds_ago, 60)}m ago"
      seconds_ago < 86_400 -> "#{div(seconds_ago, 3600)}h ago"
      true -> "#{div(seconds_ago, 86_400)}d ago"
    end
  end

  defp format_bytes(nil), do: "—"

  defp format_bytes(b) when is_integer(b) do
    cond do
      b > 1_000_000_000 -> "#{Float.round(b / 1_000_000_000, 2)} GB"
      b > 1_000_000 -> "#{Float.round(b / 1_000_000, 1)} MB"
      b > 1_000 -> "#{Float.round(b / 1_000, 1)} KB"
      true -> "#{b} B"
    end
  end

  defp health_class(:ok), do: "badge-success"
  defp health_class(:degraded), do: "badge-warning"
  defp health_class(:down), do: "badge-error"
  defp health_class(:unknown), do: "badge-ghost"
  defp health_class(_), do: "badge-error"

  defp artifact_class(:ready), do: "badge-success"
  defp artifact_class(:building), do: "badge-info"
  defp artifact_class(:pending), do: "badge-info"
  defp artifact_class(:failed), do: "badge-error"
  defp artifact_class(:gc_eligible), do: "badge-ghost"
  defp artifact_class(_), do: "badge-ghost"

  defp decision_class(:converged), do: "badge-success"
  defp decision_class(:apply_version), do: "badge-warning"
  defp decision_class(:apply_config), do: "badge-warning"
  defp decision_class(:await_artifact), do: "badge-info"
  defp decision_class(:await_heartbeat), do: "badge-info"
  defp decision_class(:paused), do: "badge-ghost"
  defp decision_class(:no_intent), do: "badge-ghost"
  defp decision_class(_), do: "badge-ghost"

  defp replica_dot_class(%{drift?: true}), do: "critical"

  defp replica_dot_class(%{replica: %{health: :ok}}), do: "online"
  defp replica_dot_class(%{replica: %{health: :degraded}}), do: "warning"
  defp replica_dot_class(_), do: ""

  defp load_build_agent_async(socket) do
    slug = socket.assigns.project.slug

    task =
      Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, fn ->
        query = "(service:#{slug} OR app_name:#{slug}) AND (level:error OR level:warning)"
        {:build_agent_logs_result, LogsClient.query_cluster(query, start: "24h", limit: 50)}
      end)

    assign(socket, :build_agent_task, task)
  end

  defp load_sigint_async(socket) do
    slug = socket.assigns.project.slug
    filters = socket.assigns.sigint_filters

    # async_nolink, like the build-agent tail: a VictoriaLogs query that dies
    # (transport reset, :brutal_kill on shutdown) must not take the LiveView
    # down with it. Results and :DOWN are matched in handle_info/2.
    Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, fn ->
      {:sigint_logs_result, sigint_query_logs(slug, filters)}
    end)

    Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, fn ->
      {:sigint_hits_result, sigint_query_histogram(slug, filters)}
    end)

    socket
  end

  defp sigint_query_logs(slug, filters) do
    query = sigint_build_query(slug, filters)
    LogsClient.query_cluster(query, start: filters.time_range, limit: @sigint_limit)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp sigint_query_histogram(slug, filters) do
    query = sigint_build_query(slug, filters)
    step = sigint_histogram_step(filters.time_range)
    LogsClient.hits_cluster(query, start: filters.time_range, step: step)
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc false
  # B-64: the same project match as get_vm_logs (quoted slug, the guest-syslog
  # VM-hostname check), so the panel and the MCP tool read the same lines.
  def sigint_build_query(slug, filters) do
    parts = ["(#{OpsCenter.Domain.FleetStatus.project_logs_match(slug)})"]

    parts =
      case filters.level do
        "all" -> parts
        level -> ["level:#{level}" | parts]
      end

    parts =
      case filters.search do
        "" -> parts
        s -> [s | parts]
      end

    Enum.join(parts, " AND ")
  end

  defp sigint_histogram_step("5m"), do: "10s"
  defp sigint_histogram_step("15m"), do: "30s"
  defp sigint_histogram_step("1h"), do: "2m"
  defp sigint_histogram_step("6h"), do: "12m"
  defp sigint_histogram_step("24h"), do: "48m"
  defp sigint_histogram_step("7d"), do: "6h"
  defp sigint_histogram_step(_), do: "5m"

  defp sigint_histogram_bars(histogram) when map_size(histogram) == 0, do: []

  defp sigint_histogram_bars(histogram) do
    sorted =
      histogram
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(-@sigint_histogram_buckets)

    max_val = sorted |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 1 end) |> max(1)

    Enum.map(sorted, fn {ts, count} ->
      %{timestamp: ts, count: count, pct: max(round(count / max_val * 100), 1)}
    end)
  end

  defp sigint_format_bar_time(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M")
      _ -> ts
    end
  end

  defp sigint_format_bar_time(_), do: ""

  defp sigint_level_badge_class("error"), do: "badge badge-error badge-sm"
  defp sigint_level_badge_class("warning"), do: "badge badge-warning badge-sm"
  defp sigint_level_badge_class("info"), do: "badge badge-info badge-sm"
  defp sigint_level_badge_class("debug"), do: "badge badge-ghost badge-sm"
  defp sigint_level_badge_class(_), do: "badge badge-sm"

  defp sigint_format_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M:%S")
      _ -> s
    end
  end

  defp sigint_format_time(_), do: ""

  # VictoriaLogs messages are routinely multi-KB stack traces. Sending 100 of
  # them in full (body + title) makes every LOGS-tab diff and every return to
  # PROGRESS enormous — over longpoll that is megabytes per keystroke. The
  # detail pane still shows the complete message; the table gets a preview.
  @sigint_preview_chars 400

  defp sigint_preview(nil), do: ""

  defp sigint_preview(msg) when is_binary(msg) do
    if String.length(msg) > @sigint_preview_chars do
      String.slice(msg, 0, @sigint_preview_chars) <> "…"
    else
      msg
    end
  end

  defp sigint_preview(other), do: inspect(other)

  attr :project, :any, required: true
  attr :sigint_logs, :list, default: []
  attr :sigint_hits, :map, default: %{}
  attr :sigint_loading, :boolean, default: false
  attr :sigint_selected_log, :any, default: nil
  attr :sigint_error, :any, default: nil
  attr :sigint_filters, :map, default: %{level: "all", search: "", time_range: "1h"}
  attr :sigint_live_tail, :boolean, default: false
  attr :build_agent_logs, :list, default: []
  attr :build_agent_loading, :boolean, default: false
  attr :build_agent_show, :boolean, default: false

  defp sigint_panel(assigns) do
    ~H"""
    <%!-- B-64: which environment's logs these are; the TEST | LIVE switch
        above opens the other member on this tab. --%>
    <div data-logs-env class="mb-2 font-mono text-xs uppercase tracking-wider opacity-70">
      Logs · {OpsCenter.Projects.Stage.label(@project)} · {@project.slug}
    </div>
    <form id="sigint-filter-form" phx-change="sigint_filter" class="cyber-card p-3 mb-4">
      <div class="flex flex-wrap gap-3 items-end">
        <div class="form-control">
          <label class="label py-0">
            <span class="label-text uppercase text-xs tracking-wider">Level</span>
          </label>
          <select name="level" class="select select-bordered select-sm">
            <option value="all" selected={@sigint_filters.level == "all"}>ALL</option>
            <option value="error" selected={@sigint_filters.level == "error"}>ERROR</option>
            <option value="warning" selected={@sigint_filters.level == "warning"}>WARNING</option>
            <option value="info" selected={@sigint_filters.level == "info"}>INFO</option>
            <option value="debug" selected={@sigint_filters.level == "debug"}>DEBUG</option>
          </select>
        </div>

        <div class="form-control">
          <label class="label py-0">
            <span class="label-text uppercase text-xs tracking-wider">Range</span>
          </label>
          <select name="time_range" class="select select-bordered select-sm">
            <option value="5m" selected={@sigint_filters.time_range == "5m"}>5 MIN</option>
            <option value="15m" selected={@sigint_filters.time_range == "15m"}>15 MIN</option>
            <option value="1h" selected={@sigint_filters.time_range == "1h"}>1 HOUR</option>
            <option value="6h" selected={@sigint_filters.time_range == "6h"}>6 HOURS</option>
            <option value="24h" selected={@sigint_filters.time_range == "24h"}>24 HOURS</option>
            <option value="7d" selected={@sigint_filters.time_range == "7d"}>7 DAYS</option>
          </select>
        </div>

        <div class="form-control flex-1">
          <label class="label py-0">
            <span class="label-text uppercase text-xs tracking-wider">Search (LogsQL)</span>
          </label>
          <input
            type="text"
            name="search"
            value={@sigint_filters.search}
            placeholder="Search intercepts..."
            class="input input-bordered input-sm w-full font-mono"
            phx-debounce="500"
          />
        </div>

        <button
          type="button"
          class={[
            "btn btn-sm tracking-wider",
            if(@sigint_live_tail, do: "btn-primary", else: "btn-ghost")
          ]}
          phx-click="sigint_toggle_tail"
        >
          <.icon name="hero-arrow-path" class="size-4" />
          {if @sigint_live_tail, do: "LIVE", else: "TAIL"}
        </button>
      </div>
    </form>

    <div :if={sigint_histogram_bars(@sigint_hits) != []} class="cyber-card p-3 mb-4">
      <div class="text-xs tracking-wider text-primary/50 mb-2">// SIGNAL FREQUENCY</div>
      <div class="flex items-end gap-px h-12">
        <div
          :for={bar <- sigint_histogram_bars(@sigint_hits)}
          class="flex-1 bg-primary/60 hover:bg-primary rounded-t-sm transition-colors min-w-[2px]"
          style={"height: #{bar.pct}%"}
          title={"#{sigint_format_bar_time(bar.timestamp)}: #{bar.count}"}
        >
        </div>
      </div>
      <div class="flex justify-between text-xs text-base-content/40 mt-1">
        <span :if={hd = List.first(sigint_histogram_bars(@sigint_hits))}>
          {sigint_format_bar_time(hd.timestamp)}
        </span>
        <span :if={tl = List.last(sigint_histogram_bars(@sigint_hits))}>
          {sigint_format_bar_time(tl.timestamp)}
        </span>
      </div>
    </div>

    <div :if={@sigint_error} class="alert alert-error mb-4 tracking-wider text-sm">
      <.icon name="hero-exclamation-triangle" class="size-5" />
      <span>SIGNAL ERROR // {@sigint_error}</span>
    </div>

    <div :if={@sigint_loading} class="flex justify-center py-8">
      <span class="loading loading-spinner loading-lg text-primary"></span>
    </div>

    <.empty_state
      :if={!@sigint_loading and @sigint_logs == []}
      message="No log lines for this mission in this range. Widen the time range or change the filters."
      icon_name="hero-signal"
    />

    <div :if={!@sigint_loading and @sigint_logs != []} class="flex gap-4">
      <div class={["overflow-x-auto", if(@sigint_selected_log, do: "flex-1", else: "w-full")]}>
        <div class="text-xs text-base-content/50 mb-1 tracking-wider">
          {length(@sigint_logs)} INTERCEPTS // {@project.slug}
        </div>
        <table class="table table-xs table-zebra w-full font-mono">
          <thead>
            <tr>
              <th class="w-24 uppercase text-xs tracking-wider">Time</th>
              <th class="w-16 uppercase text-xs tracking-wider">Level</th>
              <th class="w-20 uppercase text-xs tracking-wider">Host</th>
              <th class="uppercase text-xs tracking-wider">Message</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={{log, idx} <- Enum.with_index(@sigint_logs)}
              class={["hover cursor-pointer", if(@sigint_selected_log == log, do: "bg-primary/10")]}
              phx-click="sigint_select_log"
              phx-value-idx={idx}
            >
              <td class="whitespace-nowrap text-xs">{sigint_format_time(log["_time"])}</td>
              <td>
                <span class={sigint_level_badge_class(log["level"])}>{log["level"]}</span>
              </td>
              <td class="text-xs">{log["host"] || "-"}</td>
              <td class="text-xs max-w-lg truncate" title={sigint_preview(log["_msg"])}>
                {sigint_preview(log["_msg"])}
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div
        :if={@sigint_selected_log}
        class="w-80 shrink-0 cyber-card p-4 overflow-y-auto max-h-[60vh] sticky top-4"
      >
        <div class="flex items-center justify-between mb-3">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">// Signal Detail</h3>
          <button phx-click="sigint_close_detail" class="btn btn-ghost btn-xs">
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>
        <div class="space-y-3 text-xs font-mono">
          <div>
            <div class="text-base-content/50 mb-1 tracking-wider">TIMESTAMP</div>
            <div>{@sigint_selected_log["_time"]}</div>
          </div>
          <div>
            <div class="text-base-content/50 mb-1 tracking-wider">LEVEL</div>
            <span class={sigint_level_badge_class(@sigint_selected_log["level"])}>
              {@sigint_selected_log["level"]}
            </span>
          </div>
          <div>
            <div class="text-base-content/50 mb-1 tracking-wider">HOST</div>
            <div>{@sigint_selected_log["host"] || "-"}</div>
          </div>
          <div :if={@sigint_selected_log["module"]}>
            <div class="text-base-content/50 mb-1 tracking-wider">MODULE</div>
            <div class="break-all">{@sigint_selected_log["module"]}</div>
          </div>
          <div>
            <div class="text-base-content/50 mb-1 tracking-wider">MESSAGE</div>
            <div class="whitespace-pre-wrap break-all bg-base-300 p-2 rounded max-h-48 overflow-y-auto">
              {@sigint_selected_log["_msg"]}
            </div>
          </div>
        </div>
      </div>
    </div>

    <%!-- Build Agent logs --%>
    <div class="mt-6">
      <button
        phx-click="sigint_toggle_build_agent"
        class="btn btn-ghost btn-xs tracking-wider flex items-center gap-2"
      >
        <.icon
          name="hero-chevron-down"
          class={["size-3 transition-transform", @build_agent_show && "rotate-180"]}
        /> Build Agent Logs
      </button>

      <div :if={@build_agent_show} class="mt-3">
        <div :if={@build_agent_loading} class="flex justify-center py-6">
          <span class="loading loading-spinner loading-md text-primary"></span>
        </div>

        <div :if={!@build_agent_loading && @build_agent_logs != []} class="overflow-x-auto">
          <table class="table table-xs table-zebra w-full font-mono">
            <thead>
              <tr>
                <th class="w-24 uppercase text-xs tracking-wider">Time</th>
                <th class="w-16 uppercase text-xs tracking-wider">Level</th>
                <th class="uppercase text-xs tracking-wider">Message</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={log <- @build_agent_logs} class="hover">
                <td class="whitespace-nowrap text-xs">{sigint_format_time(log["_time"])}</td>
                <td>
                  <span class={sigint_level_badge_class(log["level"])}>{log["level"]}</span>
                </td>
                <td class="text-xs max-w-lg truncate" title={sigint_preview(log["_msg"])}>
                  {sigint_preview(log["_msg"])}
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <.empty_state
          :if={!@build_agent_loading && @build_agent_logs == []}
          message="No build agent logs for the last 24h"
          icon_name="hero-wrench"
        />
      </div>
    </div>
    """

    # ── App health helpers ────────────────────────────────────────────

    # ── Team / config helpers ──────────────────────────────────────────
  end

  # B-5112: what is on its way to this project, from what build_mission_data
  # already read plus the open release. authz: project access checked in mount;
  # the release adds only this project's own step.
  defp pending_update(project, intent, replicas, decisions, github_state) do
    # authz: project access checked in mount; reads only this project's own release step
    read = &safe_list(SafeRead.read(&1, authorize?: false))

    %{
      projects: [project],
      intents: List.wrap(intent),
      replicas: replicas,
      decisions: decisions,
      release: OpsCenter.PendingUpdates.open_release(read),
      git_states: List.wrap(github_state)
    }
    |> OpsCenter.PendingUpdates.compute(DateTime.utc_now())
    |> Map.get(project.id)
  end

  defp safe_list({:ok, list}), do: list
  defp safe_list(_), do: []

  defp load_github_state(project_id) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case ProjectGitState.get_by_project_id(project_id, authorize?: false) do
      {:ok, state} -> state
      _ -> nil
    end
  end

  defp load_app_health(project_id) do
    # authz: project access checked in mount (require_project_access); data is this project only
    case HealthCheck.for_project(project_id, authorize?: false) do
      {:ok, [check | _]} -> check
      _ -> nil
    end
  end

  defp format_uptime(nil), do: "-"

  defp format_uptime(seconds) when is_integer(seconds) do
    cond do
      seconds < 60 -> "#{seconds}s"
      seconds < 3600 -> "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
      seconds < 86_400 -> "#{div(seconds, 3600)}h #{div(rem(seconds, 3600), 60)}m"
      true -> "#{div(seconds, 86_400)}d #{div(rem(seconds, 86_400), 3600)}h"
    end
  end

  defp format_number(nil), do: "-"
  defp format_number(n) when is_integer(n), do: Integer.to_string(n)

  defp format_memory_map(nil), do: "-"

  defp format_memory_map(mem) when is_map(mem) do
    total = mem["total"] || 0
    "#{total} MB total"
  end

  # ── Pipeline helpers ──────────────────────────────────────────────

  # Light update: re-fetch only the active building row to pick up the new log_tail.
  # Avoids re-querying all 30 rows on every log line (build_agent posts ~5-10/sec).
  defp update_active_build_log(socket, build_queue_id) do
    case socket.assigns.pipeline_active_build do
      %{id: ^build_queue_id} ->
        # authz: project access checked in mount (require_project_access); data is this project only
        case SafeRead.get(BuildQueue, build_queue_id, authorize?: false) do
          {:ok, row} -> assign(socket, :pipeline_active_build, row)
          _ -> socket
        end

      _ ->
        socket
    end
  end

  # B-3314: runs inside the :pipeline_queue task.
  defp read_pipeline_queue(project_id) do
    queue =
      BuildQueue
      |> Ash.Query.filter(project_id == ^project_id)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(30)
      # authz: project access checked in mount (require_project_access); data is this project only
      |> SafeRead.read(authorize?: false)
      |> case do
        {:ok, queue} -> queue
        _ -> []
      end

    active_build = Enum.find(queue, &(&1.status == :building))
    {queue, active_build}
  end

  defp load_pipeline_errors_async(socket) do
    slug = socket.assigns.project.slug

    task =
      Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, fn ->
        query = "(service:#{slug} OR app_name:#{slug}) AND (level:error OR level:warning)"
        {:pipeline_errors_result, LogsClient.query_cluster(query, start: "6h", limit: 100)}
      end)

    assign(socket, :pipeline_errors_task, task)
  end

  defp superseded?(%{status: :cancelled, error_message: msg}) when is_binary(msg) do
    String.contains?(msg, "superseded")
  end

  defp superseded?(_), do: false

  defp load_dependency_snapshot(project_id) do
    snapshot =
      DependencySnapshot
      |> Ash.Query.filter(project_id == ^project_id)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(1)
      # authz: project access checked in mount (require_project_access); data is this project only
      |> SafeRead.read(authorize?: false)

    case snapshot do
      {:ok, [s | _]} -> s
      _ -> nil
    end
  end

  # B-3314: runs inside the :settings_team task; the all-users read only
  # happens for operators who can actually use the add-member dropdown.
  defp build_settings_team(project_id, can_manage) do
    members = load_memberships_with_users(project_id)

    if can_manage do
      # authz: user list for the team tab, built only when can_manage
      {:ok, all} = SafeRead.read(User, authorize?: false)
      member_user_ids = MapSet.new(members, fn {m, _u} -> m.user_id end)
      available = Enum.reject(all, fn u -> MapSet.member?(member_user_ids, u.id) end)
      {members, all, available}
    else
      {members, [], []}
    end
  end

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {n, _} -> n
      :error -> default
    end
  end

  defp parse_int(_, default), do: default
end

defmodule OpsCenterWeb.AlertsLive do
  @moduledoc """
  Alerts, at `/alerts` (B-5397; was `/dashboard`, DashboardLive). Tabs,
  `?tab=`:

  - Alerts: the alert board, filtered by project and category from the URL
    (B-2316), and the alert history.
  - Situations (B-5404): every open situation, ranked, with the agent's
    agreement with you and (admins) the verdict form. `owner=person` keeps
    the ones waiting on a person. Each situation has an anchor,
    `#situation-<id>`, that Mission Control links to.
  - Health checks: application health, failing checks and every check.

  The old dashboard's cluster mesh is on Servers > Services; its server
  cards, counts and running deployments are on Servers, Mission Control and
  Deployments.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.BoardComponents, only: [situation_card: 1, agreement: 1, verdict_label: 1]

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.Project
  alias OpsCenter.MissionControl.Board
  alias OpsCenter.Monitoring.Category
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  # B-5398: same rule as the sidebar entry.
  on_mount {OpsCenterWeb.LiveUserAuth, {:require, :fleet}}

  @refresh_interval 5_000
  @tabs [alerts: "Alerts", situations: "Situations", checks: "Health checks"]

  # B-5404: the situation board is a heavy read, refreshed at the
  # correlator's cadence rather than the alert board's.
  @situations_refresh_ms 60_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Broadcaster.subscribe(:health)
      Broadcaster.subscribe(:alerts)
      schedule_refresh()
    end

    {:ok,
     socket
     |> assign(page_title: OpsCenterWeb.Nav.title(:alerts))
     |> assign(:filters, %{project: nil, category: nil})
     |> assign(:tab, :alerts)
     |> assign(:filter_projects, filter_projects(socket.assigns.current_user))
     |> assign(:categories, Category.all())}
  end

  # The board's filters live in the URL, so a filtered board can be linked
  # and survives a reload. Data loads here, not in mount, so the first render
  # already honours them.
  @impl true
  def handle_params(params, _uri, socket) do
    if Map.has_key?(socket.assigns, :filters) do
      {:noreply,
       socket
       |> assign(:filters, parse_filters(params))
       |> assign(:owner_filter, if(params["owner"] == "person", do: :person))
       |> assign(:tab, tab_param(params, @tabs))
       |> load_data()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      params
      |> Map.take(["project", "category"])
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)

    {:noreply, push_patch(socket, to: ~p"/alerts?#{query}")}
  end

  # B-2620 / B-5404: the owner's verdict on a situation, admin-only (enforced
  # in Dispositions.check_mode/2 too). The flash says it in words.
  def handle_event("label", %{"situation_id" => id, "verdict" => verdict} = params, socket) do
    if can?(socket.assigns.current_user, :admin) do
      note = if params["note"] in [nil, ""], do: nil, else: params["note"]

      case OpsCenter.Insight.Dispositions.record_owner(
             id,
             verdict,
             note,
             socket.assigns.current_user
           ) do
        {:ok, r} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             "Labelled as #{String.downcase(article(verdict_label(r.verdict)))}."
           )
           |> load_situations()}

        {:error, e} ->
          {:noreply, put_flash(socket, :error, "The verdict was not recorded: #{label_error(e)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Only an admin can do that.")}
    end
  end

  defp article("Noise"), do: "noise"
  defp article(<<first, _::binary>> = label) when first in ~c"AEIOU", do: "an " <> label
  defp article(label), do: "a " <> label

  defp label_error(%{errors: [first | _]}), do: Exception.message(first)
  defp label_error(e) when is_exception(e), do: Exception.message(e)
  defp label_error(e), do: inspect(e)

  @doc false
  def parse_filters(params) do
    category = Enum.find(Category.all(), &(Atom.to_string(&1) == params["category"]))

    project =
      case params["project"] do
        slug when is_binary(slug) and slug != "" -> slug
        _ -> nil
      end

    %{project: project, category: category}
  end

  defp filter_projects(actor) do
    {:ok, projects} = safe(Ash.Query.sort(Project, :slug), actor: actor, page: false)
    Enum.map(projects, & &1.slug)
  end

  defp alert_query(action, filters, actor) do
    Alert
    |> Ash.Query.for_read(action, %{project: filters.project, category: filters.category}, actor: actor)
    |> Ash.Query.load(:project)
  end

  defp owner_slug(%{project: %{slug: slug}}), do: slug
  defp owner_slug(_), do: nil

  @impl true
  def handle_info(:refresh, %{assigns: %{tab: :situations}} = socket) do
    schedule_refresh()

    stale? =
      System.monotonic_time(:millisecond) - (socket.assigns[:situations_loaded_at] || 0) >=
        @situations_refresh_ms

    {:noreply, if(stale?, do: load_situations(socket), else: socket)}
  end

  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, load_data(socket)}
  end

  def handle_info({topic, _payload}, %{assigns: %{tab: :situations}} = socket) when topic in [:health, :alerts],
    do: {:noreply, socket}

  def handle_info({topic, _payload}, socket) when topic in [:health, :alerts], do: {:noreply, load_data(socket)}

  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_interval)

  defp load_data(%{assigns: %{tab: :situations}} = socket), do: load_situations(socket)

  defp load_data(%{assigns: %{tab: :checks}} = socket) do
    actor = socket.assigns.current_user
    {:ok, health_checks} = safe(HealthCheck, actor: actor, page: false)
    failing_checks = Enum.filter(health_checks, &(&1.status in [:warning, :critical]))

    overall_status =
      cond do
        Enum.any?(health_checks, &(&1.status == :critical)) -> :critical
        failing_checks != [] -> :warning
        true -> :healthy
      end

    assign(socket,
      health_checks: health_checks,
      failing_checks: failing_checks,
      overall_status: overall_status,
      app_health: app_health(health_checks, actor)
    )
  end

  defp load_data(socket) do
    # SafeRead degrades gracefully on transient DB errors — Playbook P7/P8.
    actor = socket.assigns.current_user
    filters = socket.assigns.filters
    {:ok, active_alerts} = safe(alert_query(:active, filters, actor), actor: actor, page: false)
    {:ok, recent} = safe(alert_query(:recent, filters, actor), actor: actor, page: false)

    assign(socket, active_alerts: active_alerts, recent_alerts: Enum.take(recent, 20))
  end

  defp load_situations(socket) do
    board =
      Board.assemble(Board.load(socket.assigns.current_user))

    situations =
      case socket.assigns.owner_filter do
        :person ->
          Enum.filter(board.situations.all, &(&1.ownership in ["needs_human", "stalled"]))

        nil ->
          board.situations.all
      end

    assign(socket,
      situations: situations,
      agreement: board.agreement,
      situations_loaded_at: System.monotonic_time(:millisecond)
    )
  end

  # Compact per-app health from the HTTP checks that report metadata.
  defp app_health(health_checks, actor) do
    checks = Enum.filter(health_checks, &(&1.check_type == :http && &1.metadata != %{}))
    project_ids = checks |> Enum.map(& &1.project_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    projects =
      if project_ids == [] do
        %{}
      else
        {:ok, list} = safe(Ash.Query.filter(Project, id in ^project_ids), actor: actor)
        Map.new(list, &{&1.id, &1})
      end

    Enum.map(checks, fn check ->
      project = Map.get(projects, check.project_id)
      vm = check.metadata["vm"] || %{}
      cluster = check.metadata["cluster"] || %{}

      %{
        name: project && project.name,
        slug: project && project.slug,
        status: check.status,
        response_time_ms: check.response_time_ms,
        uptime_seconds: vm["uptime_seconds"],
        memory_mb: get_in(vm, ["memory_mb", "total"]),
        run_queue: vm["run_queue"],
        cluster_missing: (cluster["missing_nodes"] || []) != [],
        checks_failing:
          check.metadata["checks"]
          |> Kernel.||(%{})
          |> Enum.any?(fn {_k, v} -> v["status"] != "ok" end)
      }
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:alerts)}
      subtitle="Open alerts, their history, and the health checks behind them."
    />

    <.page_tabs path="/alerts" tabs={tabs()} active={@tab} />

    <div :if={@tab == :alerts}>
      <.form
        for={%{}}
        id="alert-filters"
        phx-change="filter"
        class="flex flex-wrap items-center gap-2 mb-4"
      >
        <select name="project" class="select select-sm select-bordered" aria-label="Mission">
          <option value="">All missions</option>
          <option :for={slug <- @filter_projects} value={slug} selected={@filters.project == slug}>
            {slug}
          </option>
        </select>
        <select name="category" class="select select-sm select-bordered" aria-label="Category">
          <option value="">All categories</option>
          <option :for={c <- @categories} value={c} selected={@filters.category == c}>
            {OpsCenterWeb.Labels.status(c)}
          </option>
        </select>
      </.form>

      <section id="alert-board" class="mb-8">
        <h2 class="text-base font-bold text-primary mb-3">
          Alert board ({length(@active_alerts)})
        </h2>
        <div :if={@active_alerts != []} class="space-y-2">
          <div
            :for={alert <- @active_alerts}
            class={[
              "cyber-card p-4 border-l-4",
              alert.severity == :critical && "border-l-error bg-error/10",
              alert.severity == :warning && "border-l-warning bg-warning/10"
            ]}
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="flex flex-wrap items-center gap-2">
                <.status_badge
                  status={alert.severity}
                  label={OpsCenterWeb.Labels.status(alert.severity)}
                />
                <span class="font-medium text-sm">{alert.service_name}</span>
                <span class="text-sm text-base-content/70">{alert_type(alert.alert_type)}</span>
                <.status_badge status={:none} label={OpsCenterWeb.Labels.status(alert.category)} />
                <span :if={owner_slug(alert)} class="font-mono text-sm text-base-content/70">
                  {owner_slug(alert)}
                </span>
              </div>
              <div class="flex items-center gap-3 text-xs text-base-content/70">
                <span>{alert.consecutive_failures} failures in a row</span>
                <span :if={alert.first_failed_at}>since {relative(alert.first_failed_at)}</span>
                <span :if={alert.notified_at}>Notified</span>
              </div>
            </div>
            <p :if={alert.message} class="text-sm text-base-content/80 mt-1 font-mono">
              {alert.message}
            </p>
          </div>
        </div>
        <.empty_state
          :if={@active_alerts == []}
          message="No open alerts."
          icon_name="hero-shield-check"
        />
      </section>

      <section id="alert-history">
        <h2 class="text-base font-bold text-primary mb-3">History (last 20)</h2>
        <div :if={@recent_alerts != []} class="overflow-x-auto">
          <.table id="alert-history-table" rows={@recent_alerts}>
            <:col :let={alert} label="Status">
              <.status_badge
                status={history_tone(alert.status)}
                label={OpsCenterWeb.Labels.status(alert.status)}
              />
            </:col>
            <:col :let={alert} label="Severity">{OpsCenterWeb.Labels.status(alert.severity)}</:col>
            <:col :let={alert} label="Service">
              <span class="font-mono">{alert.service_name}</span>
            </:col>
            <:col :let={alert} label="Type" hide_below={:md}>{alert_type(alert.alert_type)}</:col>
            <:col :let={alert} label="Failures" hide_below={:md}>{alert.consecutive_failures}</:col>
            <:col :let={alert} label="Started"><.time at={alert.first_failed_at} /></:col>
            <:col :let={alert} label="Resolved"><.time at={alert.resolved_at} /></:col>
            <:col :let={alert} label="Duration" hide_below={:md}>
              {duration(alert.first_failed_at, alert.resolved_at)}
            </:col>
          </.table>
        </div>
        <.empty_state
          :if={@recent_alerts == []}
          message="No alerts yet."
          icon_name="hero-shield-check"
        />
      </section>
    </div>

    <div :if={@tab == :situations} id="situations">
      <.agreement agreement={@agreement} />
      <div class="flex items-center gap-3 mb-3 text-xs">
        <.link
          patch={~p"/alerts?tab=situations"}
          class={["link", is_nil(@owner_filter) && "link-primary font-bold"]}
        >
          All
        </.link>
        <.link
          patch={~p"/alerts?tab=situations&owner=person"}
          class={["link", @owner_filter == :person && "link-primary font-bold"]}
        >
          Waiting on a person
        </.link>
      </div>
      <.empty_state
        :if={@situations == []}
        message={
          if @owner_filter,
            do: "No situation is waiting on a person.",
            else: "No open situations."
        }
      />
      <div class="space-y-2">
        <.situation_card
          :for={s <- @situations}
          situation={s}
          can_label={can?(@current_user, :admin)}
        />
      </div>
    </div>

    <div :if={@tab == :checks}>
      <div class={[
        "alert mb-6",
        @overall_status == :healthy && "alert-success",
        @overall_status == :warning && "alert-warning",
        @overall_status == :critical && "alert-error"
      ]}>
        <.icon name={status_icon(@overall_status)} class="size-5" />
        <span class="font-bold text-sm">{status_text(@overall_status)}</span>
      </div>

      <section :if={@app_health != []} id="app-health" class="mb-8">
        <h2 class="text-base font-bold text-primary mb-3">Applications ({length(@app_health)})</h2>
        <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-4 gap-3">
          <.link
            :for={app <- @app_health}
            navigate={"/missions/#{app.slug}"}
            class={[
              "cyber-card p-3 flex items-center gap-3 hover:bg-base-200/50",
              app.status == :passing && "border border-success/20",
              app.status == :warning && "border border-warning/30 bg-warning/5",
              app.status == :critical && "border border-error/30 bg-error/5"
            ]}
          >
            <div class="flex-1 min-w-0">
              <div class="text-sm font-medium truncate">{app.name || app.slug}</div>
              <div class="flex flex-wrap items-center gap-2 mt-0.5 text-xs text-base-content/70 font-mono">
                <span :if={app.response_time_ms}>{app.response_time_ms} ms</span>
                <span :if={app.uptime_seconds}>up {uptime(app.uptime_seconds)}</span>
                <span :if={app.memory_mb}>{app.memory_mb} MB</span>
                <span :if={app.run_queue && app.run_queue > 0} class="text-warning">
                  run queue {app.run_queue}
                </span>
                <span :if={app.cluster_missing} class="text-warning">cluster node missing</span>
                <span :if={app.checks_failing} class="text-error">check failing</span>
              </div>
            </div>
            <.status_badge status={app.status} />
          </.link>
        </div>
      </section>

      <section :if={@failing_checks != []} id="failing-checks" class="mb-8">
        <h2 class="text-base font-bold text-error mb-3">Failing checks</h2>
        <div class="space-y-2">
          <div :for={check <- @failing_checks} class="alert alert-error alert-sm">
            <.icon name="hero-exclamation-circle" class="size-4" />
            <span class="text-sm">
              {check.output ||
                "#{OpsCenterWeb.Labels.status(check.check_type)} check: #{OpsCenterWeb.Labels.status(check.status)}"}
            </span>
          </div>
        </div>
      </section>

      <section id="health-checks">
        <h2 class="text-base font-bold text-primary mb-3">Health checks</h2>
        <.health_grid :if={@health_checks != []} checks={@health_checks} />
        <.empty_state
          :if={@health_checks == []}
          message="No health checks have reported yet."
          icon_name="hero-heart"
        />
      </section>
    </div>
    """
  end

  defp tabs, do: @tabs

  defp status_icon(:healthy), do: "hero-check-circle"
  defp status_icon(:warning), do: "hero-exclamation-triangle"
  defp status_icon(:critical), do: "hero-x-circle"

  defp status_text(:healthy), do: "All checks pass."
  defp status_text(:warning), do: "Some checks are failing."
  defp status_text(:critical), do: "A critical check is failing."

  defp uptime(seconds) when is_integer(seconds) do
    cond do
      seconds < 3600 -> "#{div(seconds, 60)} min"
      seconds < 86_400 -> "#{div(seconds, 3600)} h"
      true -> "#{div(seconds, 86_400)} days"
    end
  end

  defp uptime(_), do: "—"

  defp alert_type(type), do: type |> to_string() |> String.replace("_", " ")

  defp relative(dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "just now"
      diff < 3600 -> "#{div(diff, 60)} min ago"
      diff < 86_400 -> "#{div(diff, 3600)} h #{div(rem(diff, 3600), 60)} min ago"
      true -> "#{div(diff, 86_400)} days ago"
    end
  end

  # An open alert is the bad state: "active" would read as healthy.
  defp history_tone(:active), do: :error
  defp history_tone(:acknowledged), do: :warning
  defp history_tone(:resolved), do: :ok
  defp history_tone(other), do: other

  defp duration(nil, _), do: "—"
  defp duration(_, nil), do: "ongoing"

  defp duration(from, to) do
    diff = DateTime.diff(to, from, :second)

    cond do
      diff < 60 -> "#{diff} s"
      diff < 3600 -> "#{div(diff, 60)} min"
      true -> "#{div(diff, 3600)} h #{div(rem(diff, 3600), 60)} min"
    end
  end

  # Crash-proof read with `[]` fallback (Playbook P7/P8).
  defp safe(query_or_module, opts) do
    case OpsCenter.Ash.SafeRead.read(query_or_module, opts) do
      {:ok, list} ->
        {:ok, list}

      {:error, reason} ->
        require Logger

        Logger.warning("AlertsLive.safe read failed: #{inspect(reason)}")
        {:ok, []}
    end
  end
end

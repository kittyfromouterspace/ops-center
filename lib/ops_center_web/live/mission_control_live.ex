defmodule OpsCenterWeb.MissionControlLive do
  @moduledoc """
  Mission Control — the daily watchtower across all missions.

  Three bands:
    * **NOW** — drift, missing heartbeats, failing builds, active alerts.
    * **SOON** — intents awaiting artifact, partial artifact distribution,
      build queue depth, recent reconciler decisions that aren't converged.
    * **ROLL-UP** — one card per project with state pill.

  Admin-only (mission users redirect to their own missions).
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]
  import OpsCenterWeb.TrafficComponents, only: [fleet_traffic: 1]
  # The dashboard derivation lives in OpsCenter.MissionControl (shared with the
  # mobile API, B-158).
  alias OpsCenter.PubSub.Broadcaster

  # B-2742: how often the board re-reads by itself (the correlator's cadence).
  @board_refresh_ms 60_000

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket) do
          Broadcaster.subscribe(:replicas)
          Broadcaster.subscribe(:intents)
          Broadcaster.subscribe(:alerts)
          Broadcaster.subscribe(:deployments)
          Broadcaster.subscribe(:build_queue)
          # B-3240: the traffic strip re-reads when a rollup pass rewrites a bucket.
          Broadcaster.subscribe(:traffic)
          # B-2742: the board must also move by ITSELF. The correlator (which
          # writes the situations panel) broadcasts no topic, so without a
          # periodic re-load the top-situations list can sit for hours until
          # an unrelated event happens to fire. The correlator's cadence is
          # 1/min — re-read every minute.
          Process.send_after(self(), :board_refresh, @board_refresh_ms)
        end

        {:ok,
         socket
         |> assign(:page_title, OpsCenterWeb.Nav.title(:dashboard))
         |> load_data()
         |> load_traffic()}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, load_data(socket)}
  end

  # B-2620: the owner's live verdict. Admin-only is enforced in
  # Dispositions.check_mode/2; a non-admin gets the error flash, nothing else.
  def handle_event("label", %{"situation_id" => id, "verdict" => verdict} = params, socket) do
    case OpsCenter.Insight.Dispositions.record_owner(
           id,
           verdict,
           params["note"],
           socket.assigns.current_user
         ) do
      {:ok, r} ->
        {:noreply,
         socket
         |> put_flash(:info, "Labelled #{r.verdict} (situation #{r.status})")
         |> load_data()}

      {:error, e} ->
        {:noreply, put_flash(socket, :error, "Label not recorded: #{label_error(e)}")}
    end
  end

  @impl true
  def handle_info({topic, _payload}, socket) when topic in [:replicas, :intents, :alerts, :deployments, :build_queue] do
    {:noreply, load_data(socket)}
  end

  # B-3240: a rollup pass rewrote a traffic bucket. Read separately from
  # load_data/1 — replica/alert churn must not re-query traffic, and a traffic
  # pass must not re-derive the whole board.
  def handle_info({:traffic, _payload}, socket), do: {:noreply, load_traffic(socket)}

  # B-2742: re-arm the periodic re-read. A disconnect (tab closed) stops the
  # timer with the process; a stale timer firing after an un-subscribed state
  # is harmless (load_data is a read).
  def handle_info(:board_refresh, socket) do
    Process.send_after(self(), :board_refresh, @board_refresh_ms)
    {:noreply, load_data(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp load_data(socket) do
    data = OpsCenter.MissionControl.dashboard(socket.assigns.current_user)

    socket
    |> assign(:projects, data.projects)
    |> assign(:rows, data.rows)
    |> assign(:active_alerts, data.active_alerts)
    |> assign(:now, data.now)
    |> assign(:soon, data.soon)
    |> assign(:total_replicas, data.total_replicas)
    |> assign(:status, data.status)
    |> assign(:situations, data.situations)
    |> assign(:needs_you, data.needs_you)
    |> assign(:automation, data.automation)
    |> assign(:changes, data.changes)
    |> assign(:fleet, data.fleet)
    |> assign(:agreement, data.agreement)
    |> assign(:release_line, data.release_line)
  end

  defp load_traffic(socket) do
    socket
    |> assign(:traffic, OpsCenter.Traffic.fleet_overview())
    |> assign(:traffic_names, Map.new(socket.assigns.projects, &{&1.slug, &1.name}))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:dashboard)}
      subtitle="Every mission at a glance."
    >
      <:actions>
        <span class="text-xs font-mono text-base-content/40">// {@total_replicas} replicas</span>
        <.button id="open-alerts" navigate="/alerts" variant="ghost" size="sm">
          <.icon name="hero-bell-alert" class="size-4" /> Alerts
        </.button>
        <button class="btn btn-sm btn-outline tracking-wider" phx-click="refresh">
          REFRESH
        </button>
      </:actions>
    </.page_header>

    <%!-- B-3240: fleet traffic at the edge; each tile opens the project's TRAFFIC tab --%>
    <.fleet_traffic overview={@traffic} names={@traffic_names} />

    <%!-- B-2495 phase (a): is anything broken, what needs me, who is on it --%>
    <.status_strip status={@status} />
    <.release_strip :if={@release_line} release={@release_line} admin={can?(@current_user, :admin)} />

    <.band
      title="Top situations"
      subtitle="ranked by score, any owner"
      tone={situations_tone(@status)}
    >
      <div :if={@situations.top == []} class="cyber-card p-4 text-xs text-base-content/40 italic">
        No open situations above P4{if @situations.p4_count > 0,
          do: " (#{@situations.p4_count} at P4)"}.
      </div>
      <div :if={@situations.top != []} class="space-y-2" id="top-situations">
        <div :for={s <- @situations.top} class="cyber-card p-3 flex flex-col gap-1">
          <div class="flex items-center gap-2 min-w-0">
            <span class={"badge badge-sm font-mono " <> band_class(s.band)}>{s.band} · {s.score}</span>
            <span class="text-sm font-medium truncate">{s.title}</span>
            <span class={"badge badge-xs ml-auto shrink-0 " <> ownership_class(s.ownership)}>{s.ownership}</span>
          </div>
          <div class="text-xs text-base-content/60 flex flex-wrap gap-x-3">
            <span :for={line <- Enum.take(s.why, 2)}>{line}</span>
          </div>
          <div class="text-xs text-base-content/50 flex flex-wrap gap-x-3">
            <span :if={s.projects != []} class="font-mono">{Enum.join(s.projects, " · ")}</span>
            <span :if={s.shadow_verdict} title={s.shadow_note || ""}>sage (shadow): {s.shadow_verdict}</span>
            <span :if={s.disposition} class="text-success" id={"owner-label-#{s.id}"}>you: {s.disposition}</span>
          </div>
          <%!-- B-2620: the owner's one-click live verdict --%>
          <form
            :if={can?(@current_user, :admin)}
            phx-submit="label"
            class="flex flex-wrap items-center gap-1 text-xs"
            id={"label-#{s.id}"}
          >
            <input type="hidden" name="situation_id" value={s.id} />
            <input
              type="text"
              name="note"
              placeholder="note (optional)"
              class="input input-xs input-bordered w-40"
            />
            <button
              :for={v <- ~w(true_positive noise duplicate known benign_change)}
              type="submit"
              name="verdict"
              value={v}
              class={"btn btn-xs " <> if(s.disposition == v, do: "btn-primary", else: "btn-ghost")}
            >{String.replace(v, "_", " ")}</button>
          </form>
          <details class="text-xs text-base-content/60" id={"situation-#{s.id}"}>
            <summary class="cursor-pointer text-base-content/40">evidence</summary>
            <ul class="list-disc list-inside mt-1">
              <li :for={line <- s.why}>{line}</li>
            </ul>
            <div class="mt-1 font-mono">
              <span
                :for={f <- s.factors}
                :if={f["contribution"] > 0 or Map.has_key?(f, "floor") or f["name"] == "ownership"}
                class="mr-3"
              >
                {f["name"]}={f["value"]}{if f["floor"], do: " (floor #{f["floor"]})"}{if f["state"],
                  do: " (#{f["state"]})"}
              </span>
            </div>
            <div :if={s.ownership_evidence != %{}} class="mt-1">
              <span :for={c <- s.ownership_evidence["claims"] || []} class="mr-3">claim {c["phase"]} job={c[
                "job"
              ]}</span>
              <span :for={p <- s.ownership_evidence["proposals"] || []} class="mr-3">proposal {p[
                "status"
              ]}</span>
              <.link
                :for={n <- s.ownership_evidence["findings"] || []}
                navigate={"/backlog/#{n}"}
                class="link link-hover mr-3"
              >{n}</.link>
              <span :if={(s.ownership_evidence["uncovered"] || []) != []}>uncovered: {Enum.join(
                s.ownership_evidence["uncovered"],
                ", "
              )}</span>
            </div>
            <div class="mt-1 font-mono text-base-content/40">{s.key}</div>
          </details>
        </div>
        <div
          :if={@situations.more > 0 or @situations.p4_count > 0}
          class="text-xs text-base-content/40"
        >
          <span :if={@situations.more > 0}>+{@situations.more} more P1–P3 · </span>
          <span :if={@situations.p4_count > 0}>{@situations.p4_count} at P4</span>
        </div>
      </div>
    </.band>

    <%!-- B-2620: does sage agree with the owner? --%>
    <div class="cyber-card p-3 mb-8 text-xs" id="agreement">
      <span class="font-bold">sage vs you (14d):</span>
      <span :if={@agreement.pairs == 0} class="text-base-content/50">
        no situation has both verdicts yet ({@agreement.owner_labels} labelled by you)
      </span>
      <span :if={@agreement.pairs > 0}>
        {@agreement.agree} of {@agreement.pairs} agree ({round((@agreement.rate || 0) * 100)}%)
      </span>
      <div :for={d <- @agreement.disagreements} class="text-base-content/60">
        <a href={"#situation-#{d.situation_id}"} class="link link-hover">{d.title}</a>
        · sage {d.sage}, you {d.owner}{if d.owner_note, do: " (#{d.owner_note})"}
      </div>
    </div>

    <.band
      title="Needs you"
      subtitle="only what automation can't do"
      tone={if @needs_you.count > 0, do: "warning", else: "info"}
    >
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="needs-you">
        <.alert_card
          title="Approvals waiting"
          count={@needs_you.counts.approvals}
          tone="warning"
          empty="Nothing awaiting approval"
        >
          <:row :if={@needs_you.counts.approvals > 0}>
            <.link
              :if={can?(@current_user, :admin)}
              id="needs-you-approvals"
              navigate="/approvals"
              class="link link-primary text-xs"
            >
              Open approvals →
            </.link>
          </:row>
          <:row :for={p <- @needs_you.approvals}>
            <span class="font-mono">{p.tool_name}</span>
            <span class="text-base-content/50 ml-2">{p.scope_key}</span>
            <span :if={p[:incident]} class="block text-xs mt-1" id={"incident-#{p.id}"}>
              incident restart · linked {p.incident["link"]} rooted at
              <span class={"font-mono " <> if(p.incident["scope"] == "host", do: "", else: "text-warning")}>{Enum.join(
                p.incident["root_entities"] || [],
                ", "
              )} ({p.incident["scope"]}-level)</span>
              <span :if={p.incident["scope"] == "project"} class="text-warning">
                · a project-level fault: a host unit restart is unlikely to fix it
              </span>
            </span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Refused or failed (24h)"
          count={@needs_you.counts.refused}
          tone="error"
          empty="No live action refused"
        >
          <:row :for={p <- @needs_you.refused}>
            <span class="font-mono">{p.tool_name}</span>
            <span class="badge badge-xs ml-1">{p.failure_class}</span>
            <span class="text-base-content/50 ml-2">{p.outcome}</span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Situations needing a human"
          count={@needs_you.counts.situations}
          tone="warning"
          empty="None stalled or waiting on a human"
        >
          <:row :for={s <- @needs_you.situations}>
            <span class={"badge badge-xs " <> band_class(s.band)}>{s.band}</span>
            <span class="ml-1">{s.title}</span>
            <span class="badge badge-xs ml-1">{s.ownership}</span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Ops-agent findings"
          count={@needs_you.counts.findings}
          tone="warning"
          empty="No live findings"
        >
          <:row :for={f <- @needs_you.findings}>
            <.link navigate={"/backlog/#{f.number}"} class="link link-hover font-mono">{f.number}</.link>
            <span class="ml-2">{f.title}</span>
          </:row>
          <:row :if={@needs_you.findings_older > 0}>
            <span id="findings-older" class="opacity-60">
              +{@needs_you.findings_older} older (trigger no longer open, filed over 7 days ago)
            </span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Acks expiring (24h)"
          count={@needs_you.counts.expiring_acks}
          tone="warning"
          empty="No acks expiring"
        >
          <:row :for={a <- @needs_you.expiring_acks}>
            <span class="font-mono">{a.service_name}</span>
            <span class="text-base-content/50 ml-2">{a.alert_type} · until {Calendar.strftime(
              a.until,
              "%m-%d %H:%M"
            )}</span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Unreviewed incidents"
          count={@needs_you.counts.incidents}
          tone="info"
          empty="All incidents reviewed"
        >
          <:row :for={i <- @needs_you.incidents}>
            <.link navigate={"/incidents/#{i.id}"} class="link link-hover font-mono">{i.scope_key}</.link>
          </:row>
        </.alert_card>
        <.alert_card
          title="Paused intents"
          count={length(@now.paused)}
          tone={if length(@now.paused) > 0, do: "warning", else: "info"}
          empty="No missions paused"
        >
          <:row :for={r <- Enum.take(@now.paused, 8)}>
            <.link navigate={"/missions/#{r.project_slug}"} class="link link-hover">
              <span class="font-mono text-xs">{r.project_slug}</span>
            </.link>
            <span class="badge badge-xs badge-warning ml-2">paused</span>
          </:row>
        </.alert_card>
      </div>
    </.band>

    <%!-- B-2495 phase (b): is the automation keeping up, and what changed --%>
    <.band
      title="Automation at work"
      subtitle="claims, builds, swaps, proposal outcomes (7d)"
      tone={if @automation.claims.stalled > 0, do: "warning", else: "info"}
    >
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="automation">
        <.alert_card
          title="Alert claims"
          count={@automation.claims.total}
          tone={if @automation.claims.stalled > 0, do: "warning", else: "info"}
          empty="No live claims"
        >
          <:row :if={@automation.claims.total > 0}>
            <span class="text-xs font-mono text-base-content/60">
              {@automation.claims.by_phase
              |> Enum.sort()
              |> Enum.map_join(" · ", fn {p, n} -> "#{p} #{n}" end)}{if @automation.claims.stalled > 0,
                do: " · #{@automation.claims.stalled} STALLED"}
            </span>
          </:row>
          <:row :for={c <- @automation.claims.rows}>
            <span class={"badge badge-xs mr-2 " <> ownership_class(c.state)}>{c.phase}</span>
            <span class="font-mono text-xs">{c.project}/{c.category}</span>
            <span class="text-xs text-base-content/50 ml-2">{c.claimant}</span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Proposal outcomes (7d)"
          count={@automation.proposals_7d.total}
          tone={
            if @automation.proposals_7d.failed_refused + @automation.proposals_7d.failed_error > 0,
              do: "warning",
              else: "info"
          }
          empty="No proposals in 7 days"
        >
          <:row :if={@automation.proposals_7d.total > 0}>
            <span id="proposal-outcomes" class="text-xs font-mono">
              executed {@automation.proposals_7d.executed} · refused {@automation.proposals_7d.failed_refused} · error {@automation.proposals_7d.failed_error} · target gone {@automation.proposals_7d.failed_stale_target} · awaiting {@automation.proposals_7d.awaiting} · rejected {@automation.proposals_7d.rejected}
            </span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Builds in progress"
          count={length(@automation.builds)}
          tone="info"
          empty="No builds running"
        >
          <:row :for={b <- @automation.builds}>
            <span class="font-mono text-xs">{b.project}</span>
            <span class="text-xs text-base-content/50 ml-2">
              {b.status}{if b[:step], do: " · #{b.step}"} · {b.source_ref}
            </span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Swaps in progress"
          count={length(@automation.swaps)}
          tone="info"
          empty="No swaps in flight"
        >
          <:row :for={s <- @automation.swaps}>
            <span class="font-mono text-xs">{s.project}/{s.placement}</span>
            <span class="text-xs text-base-content/50 ml-2">{s.server} · {s.phase} → {s.target_version}</span>
          </:row>
        </.alert_card>
      </div>
    </.band>

    <.band
      title="What changed (24h)"
      subtitle="deploys, builds, config / secret / binding writes"
      tone={if @changes.failed_builds != [], do: "warning", else: "info"}
    >
      <div class="cyber-card p-3 text-xs" id="changes">
        <div :if={@changes.linked_situations != []} class="mb-2 text-warning">
          Linked to a change:
          <a
            :for={s <- @changes.linked_situations}
            href={"#situation-#{s.id}"}
            class="link link-hover mr-3"
          >{s.band} {s.title}</a>
        </div>
        <div :for={b <- @changes.failed_builds} class="text-error mb-1">
          build FAILED · <span class="font-mono">{b.project} {b.source_ref}</span>
          <span class="text-base-content/50 ml-2">{b.error}</span>
        </div>
        <div :if={@changes.rows == []} class="italic text-base-content/40">
          No changes in 24 hours
        </div>
        <div :for={r <- @changes.rows} class="flex gap-2 min-w-0">
          <span class="font-mono text-base-content/40 shrink-0">{Calendar.strftime(r.at, "%H:%M")}</span>
          <span class="badge badge-xs shrink-0">{r.change}</span>
          <span class="font-mono shrink-0">{r.project}{if r.server, do: "@#{r.server}"}</span>
          <span class="truncate text-base-content/60">{r.summary}</span>
        </div>
        <div :if={@changes.total > length(@changes.rows)} class="mt-1 text-base-content/40">
          +{@changes.total - length(@changes.rows)} more
        </div>
      </div>
    </.band>

    <%!-- B-2495 (b): the Now / Soon bands are gone. Drift, down, capacity and
         flapping re-derived thresholds their alert rules own (ConvergenceStuck,
         AllReplicasDown, VmDiskPressure, VmMemoryPressure via PSI); those
         arrive as situations above. Build queue and failures live in the
         automation and change bands. The API keeps `now` / `soon` for one
         release. --%>
    <%!-- B-2495 phase (c): what runs where, and how each host is doing --%>
    <.band title="Fleet" subtitle="hosts by worst situation band" tone={fleet_tone(@fleet)}>
      <div :if={@fleet == []} class="cyber-card p-4 text-xs text-base-content/40 italic">
        No hosts known
      </div>
      <div
        :if={@fleet != []}
        class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-3"
        id="fleet-map"
      >
        <div
          :for={h <- @fleet}
          class={"cyber-card p-3 text-xs border-l-4 " <> host_border(h.band)}
          id={"host-#{h.name}"}
        >
          <div class="flex items-center gap-2 mb-1">
            <span class="font-mono font-bold text-sm">{h.name}</span>
            <span :if={h.band} class={"badge badge-xs " <> band_class(h.band)}>{h.band} · {h.situation_count}</span>
            <span class="ml-auto font-mono text-base-content/60">{metrics_line(h.metrics)}</span>
          </div>
          <div :if={h.psi} class="text-base-content/60 mb-1">
            mem PSI {Float.round(h.psi.value * 1.0, 1)} ({h.psi.project})
          </div>
          <div :if={h.projects != []} class="flex flex-wrap gap-1 mb-1">
            <.link
              :for={p <- h.projects}
              navigate={"/missions/#{p.slug}"}
              class={"badge badge-xs font-mono " <> if(p.band, do: band_class(p.band), else: "badge-ghost")}
              title={if p.user_facing, do: "serves a public domain", else: "internal"}
            >{p.slug}{if p.user_facing, do: " ◉"}</.link>
          </div>
          <div :if={h.databases != []} class="text-base-content/60">
            db primary: <span class="font-mono">{Enum.join(h.databases, ", ")}</span>
          </div>
          <div :if={h.services != []} class="text-base-content/50">
            services:
            <span
              :for={sv <- h.services}
              class={"font-mono mr-2 " <> if(sv.criticality == "high", do: "text-warning", else: "")}
            >{sv.name}</span>
          </div>
        </div>
      </div>
    </.band>

    <div class="text-xs text-base-content/50 mb-8" id="all-missions-link">
      Every mission, grouped by family:
      <.link navigate={~p"/missions"} class="link link-hover">/missions</.link>
    </div>
    """
  end

  attr :status, :map, required: true

  defp status_strip(assigns) do
    ~H"""
    <div
      class="cyber-card p-3 mb-6 flex flex-wrap items-center gap-3 text-xs font-mono"
      id="status-strip"
    >
      <span class={"badge badge-sm " <> band_class(@status.worst_band)}>
        {if @status.worst_band, do: "WORST #{@status.worst_band}", else: "NO SITUATIONS"}
      </span>
      <span>P1 × {@status.p1}</span>
      <span>P2 × {@status.p2}</span>
      <span class={if @status.needs_you > 0, do: "text-warning", else: "text-base-content/50"}>needs you × {@status.needs_you}</span>
      <span class="text-base-content/60">in flight × {@status.in_flight}</span>
      <span class="text-base-content/60">paused × {@status.paused}</span>
      <span :if={@status.projects_down != []} class="badge badge-sm badge-error">
        DOWN: {Enum.join(@status.projects_down, ", ")}
      </span>
    </div>
    """
  end

  attr :release, :map, required: true
  attr :admin, :boolean, default: false

  # B-5112: an open platform release, one step per project in rollout order.
  defp release_strip(assigns) do
    ~H"""
    <div
      class="cyber-card p-3 -mt-4 mb-6 flex flex-wrap items-center gap-3 text-xs font-mono"
      id="release-strip"
    >
      <span class="badge badge-sm badge-info">RELEASE {@release.version}</span>
      <span class="text-base-content/60">{String.replace(to_string(@release.state), "_", " ")}</span>
      <span :for={step <- @release.steps}>{step.slug} {step.text}</span>
      <.link :if={@admin} navigate="/approvals" class="link link-primary ml-auto">approvals</.link>
    </div>
    """
  end

  defp label_error(%{errors: [first | _]}), do: Exception.message(first)
  defp label_error(e) when is_exception(e), do: Exception.message(e)
  defp label_error(e), do: inspect(e)

  defp fleet_tone(fleet) do
    case fleet |> Enum.map(& &1.band) |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end) do
      "P1" -> "error"
      "P2" -> "warning"
      _ -> "info"
    end
  end

  defp host_border("P1"), do: "border-error"
  defp host_border("P2"), do: "border-warning"
  defp host_border("P3"), do: "border-info"
  defp host_border(_), do: "border-base-300"

  defp metrics_line(m) when map_size(m) == 0, do: "no recent metrics"

  defp metrics_line(m) do
    [disk: "disk", memory: "mem", swap: "swap", load1: "load"]
    |> Enum.flat_map(fn {k, label} ->
      case m[k] do
        v when is_number(v) and k == :load1 -> ["#{label} #{Float.round(v * 1.0, 1)}"]
        v when is_number(v) -> ["#{label} #{round(v)}%"]
        _ -> []
      end
    end)
    |> Enum.join(" · ")
  end

  defp band_class("P1"), do: "badge-error"
  defp band_class("P2"), do: "badge-warning"
  defp band_class("P3"), do: "badge-info"
  defp band_class(_), do: "badge-ghost"

  defp ownership_class("unowned"), do: "badge-outline"
  defp ownership_class("stalled"), do: "badge-error"
  defp ownership_class("needs_human"), do: "badge-warning"
  defp ownership_class(o) when o in ["in_flight", "partial"], do: "badge-info"
  defp ownership_class(_), do: "badge-ghost"

  defp situations_tone(%{worst_band: "P1"}), do: "error"
  defp situations_tone(%{worst_band: "P2"}), do: "warning"
  defp situations_tone(_), do: "info"

  # ── Function components ──────────────────────────────────────────────

  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :tone, :string, default: "info"
  slot :inner_block, required: true

  defp band(assigns) do
    ~H"""
    <section class="mb-8">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class={[
          "text-base font-bold tracking-wider uppercase",
          band_title_class(@tone)
        ]}>
          {@title}
        </h2>
        <span :if={@subtitle} class="text-xs text-base-content/40 tracking-wider">
          {@subtitle}
        </span>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  defp band_title_class("error"), do: "text-error glow-cyan"
  defp band_title_class("warning"), do: "text-warning"
  defp band_title_class(_), do: "text-primary glow-cyan"

  attr :title, :string, required: true
  attr :count, :integer, required: true
  attr :tone, :string, default: "info"
  attr :empty, :string, default: "No items"
  slot :row

  defp alert_card(assigns) do
    ~H"""
    <div class={[
      "cyber-card p-4",
      @count > 0 && card_border(@tone)
    ]}>
      <div class="flex items-center justify-between mb-3">
        <h3 class="text-sm font-bold tracking-wider uppercase text-primary/90">{@title}</h3>
        <span class={"badge badge-sm font-mono " <> count_class(@tone, @count)}>{@count}</span>
      </div>
      <div :if={@count > 0 && @row != []} class="space-y-1.5">
        <div :for={row <- @row} class="text-xs">
          {render_slot(row)}
        </div>
      </div>
      <div :if={@count == 0} class="text-xs text-base-content/40 italic">
        {@empty}
      </div>
    </div>
    """
  end

  defp card_border("error"), do: "border-error/30"
  defp card_border("warning"), do: "border-warning/30"
  defp card_border(_), do: ""

  defp count_class(_, 0), do: "badge-success"
  defp count_class("error", _), do: "badge-error"
  defp count_class("warning", _), do: "badge-warning"
  defp count_class("success", _), do: "badge-success"
  defp count_class(_, _), do: "badge-info"
end

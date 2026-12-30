defmodule OpsCenterWeb.MissionControlLive do
  @moduledoc """
  Mission Control, the landing page (B-5404): is anything wrong, and does it
  need me? Status strip, the Needs you counts (each a link), the top five
  situations, the fleet, and the release strip while a release is open.

  The full situations list, verdicts and the agent's agreement are on
  Alerts › Situations; changes, automation and traffic on Activity.
  Fleet operators only (B-5398).
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.BoardComponents
  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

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
         |> load_data()}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, load_data(socket)}
  end

  @impl true
  def handle_info({topic, _payload}, socket) when topic in [:replicas, :intents, :alerts, :deployments, :build_queue] do
    {:noreply, load_data(socket)}
  end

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
    |> assign(:fleet, data.fleet)
    |> assign(:release_line, data.release_line)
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

    <%!-- B-2495 phase (a): is anything broken, what needs me, who is on it --%>
    <.status_strip status={@status} />
    <.release_strip :if={@release_line} release={@release_line} admin={can?(@current_user, :admin)} />

    <%!-- B-5404: one row of counts, each a link; zero counts stay, dimmed --%>
    <.band
      title="Needs you"
      subtitle="only what automation can't do"
      tone={if @needs_you.count > 0, do: "warning", else: "info"}
    >
      <div class="cyber-card p-3 flex flex-wrap gap-x-6 gap-y-2 text-sm" id="needs-you">
        <.need
          :for={n <- needs(@needs_you, @status, can?(@current_user, :admin))}
          id={n.id}
          label={n.label}
          count={n.count}
          href={n.href}
        />
      </div>
    </.band>

    <.band
      title="Top situations"
      subtitle="ranked by score, any owner"
      tone={situations_tone(@status)}
    >
      <div :if={@situations.top == []} class="cyber-card p-4 text-xs text-base-content/40 italic">
        No open situations above P4{if @situations.p4_count > 0,
          do: " (#{@situations.p4_count} at P4)"}.
      </div>
      <div :if={@situations.top != []} class="cyber-card p-3 space-y-1.5" id="top-situations">
        <.link
          :for={s <- Enum.take(@situations.top, 5)}
          navigate={"/alerts?tab=situations#situation-#{s.id}"}
          class="flex items-center gap-2 min-w-0 text-sm hover:text-primary"
        >
          <span class={"badge badge-sm font-mono shrink-0 " <> band_class(s.band)}>{s.band} · {s.score}</span>
          <span class="truncate">{s.title}</span>
          <span class={"badge badge-xs ml-auto shrink-0 " <> ownership_class(s.ownership)}>{s.ownership}</span>
        </.link>
        <div class="text-xs pt-1 flex gap-3">
          <.link navigate="/alerts?tab=situations" class="link link-primary">
            All {length(@situations.all)} situations
          </.link>
          <span :if={@situations.p4_count > 0} class="text-base-content/40">
            {@situations.p4_count} at P4
          </span>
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

  defp situations_tone(%{worst_band: "P1"}), do: "error"
  defp situations_tone(%{worst_band: "P2"}), do: "warning"
  defp situations_tone(_), do: "info"

  # B-5404: the Needs you counts, in order. A count links to the list behind
  # it; for a page the user cannot open (Approvals, Audit: admin only, B-5398)
  # the count is shown without a link.
  defp needs(needs_you, status, admin?) do
    c = needs_you.counts

    [
      %{
        id: "questions",
        label: "Questions for you",
        count: c.questions,
        href: "/inbox"
      },
      # B-5425: pending only; an accepted ticket no longer asks for anything.
      %{
        id: "assigned",
        label: "Tickets assigned to you",
        count: Map.get(c, :assigned, 0),
        href: "/inbox"
      },
      %{
        id: "approvals",
        label: "Approvals waiting",
        count: c.approvals,
        href: admin? && "/approvals"
      },
      %{
        id: "incidents",
        label: "Unreviewed incidents",
        count: c.incidents,
        href: "/incidents?filter=unreviewed"
      },
      %{
        id: "situations",
        label: "Situations needing a person",
        count: c.situations,
        href: "/alerts?tab=situations&owner=person"
      },
      %{
        id: "paused",
        label: "Paused missions",
        count: status.paused,
        href: "/drift?filter=paused"
      },
      %{
        id: "expiring-acks",
        label: "Acknowledgements expiring (24h)",
        count: c.expiring_acks,
        href: "/alerts?tab=alerts&filter=ack-expiring"
      },
      %{
        id: "refused",
        label: "Refused or failed (24h)",
        count: c.refused,
        href: admin? && "/audit?filter=failed"
      },
      %{
        id: "findings",
        label: "Agent findings",
        count: c.findings,
        href: "/logs?tab=findings&source=agent"
      }
    ]
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :href, :any, default: nil

  defp need(assigns) do
    ~H"""
    <.link
      :if={@href}
      id={"needs-you-#{@id}"}
      navigate={@href}
      class={["flex items-baseline gap-2 hover:text-primary", @count == 0 && "opacity-40"]}
    >
      <span class={["font-mono font-bold", @count > 0 && "text-warning"]}>{@count}</span>
      <span>{@label}</span>
    </.link>
    <span
      :if={!@href}
      id={"needs-you-#{@id}"}
      class={["flex items-baseline gap-2", @count == 0 && "opacity-40"]}
    >
      <span class={["font-mono font-bold", @count > 0 && "text-warning"]}>{@count}</span>
      <span>{@label}</span>
    </span>
    """
  end
end

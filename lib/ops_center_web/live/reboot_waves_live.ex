defmodule OpsCenterWeb.RebootWavesLive do
  @moduledoc """
  B-3042: the reboot wave's monitoring surface. Read-only — the active wave (or
  the latest one) with every host's state and reason, the abort reason, and the
  event log, plus recent waves. Waves are started by `start_reboot_wave`, never
  from here.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Domain.RebootWave

  @refresh_ms 15_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)

    {:ok,
     socket
     |> assign(page_title: OpsCenterWeb.Nav.title(:reboot_waves), active_tab: :reboot_waves)
     |> load()}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, load(socket)}
  end

  defp load(socket) do
    waves =
      RebootWave
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(20)
      # authz: admin live_session (live_admin_required)
      |> Ash.read!(authorize?: false)

    current = Enum.find(waves, &(&1.status == :active)) || List.first(waves)
    assign(socket, waves: waves, current: current)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:reboot_waves)}
      subtitle="Kernel reboots, one server at a time."
    />

    <div :if={@current == nil} id="reboot-waves-empty">
      <.empty_state
        message="No reboot wave has run yet."
        icon_name="hero-arrow-path"
      >
        <:action>
          A wave is started through the API (the MCP tool <code>start_reboot_wave</code>), not from
          this page. Once one runs, its progress shows here.
        </:action>
      </.empty_state>
    </div>

    <div :if={@current} class="cyber-card p-4 mb-6">
      <div class="flex items-center gap-3 mb-3">
        <.status_badge status={@current.status} />
        <span class={[
          "badge badge-sm",
          @current.dry_run && "badge-ghost",
          !@current.dry_run && "badge-warning"
        ]}>
          {if @current.dry_run, do: "dry run", else: "real"}
        </span>
        <span class="text-xs text-base-content/50 font-mono">{@current.id}</span>
        <span class="text-xs text-base-content/50">by {@current.started_by}</span>
      </div>

      <p :if={@current.abort_reason} class="text-error text-sm mb-3">
        ABORTED: {@current.abort_reason}
      </p>

      <table class="table table-sm">
        <thead>
          <tr>
            <th>Host</th><th>Type</th><th>Kernel</th><th>State</th><th>Reason</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={h <- @current.hosts}>
            <td class="font-mono">{h["server"]}</td>
            <td>{h["host_type"]}</td>
            <td class="font-mono text-xs">{h["kernel_running"]} → {h["kernel_target"]}</td>
            <td><span class={["badge badge-sm", state_class(h["state"])]}>{h["state"]}</span></td>
            <td class="text-xs whitespace-pre-wrap max-w-xl">{h["reason"]}</td>
          </tr>
        </tbody>
      </table>

      <details class="mt-3">
        <summary class="text-xs uppercase tracking-wider text-base-content/50 cursor-pointer">
          Events
        </summary>
        <ul class="text-xs font-mono mt-2 space-y-1">
          <li :for={e <- @current.events}>{e["at"]} [{e["kind"]}] {e["detail"]}</li>
        </ul>
      </details>
    </div>

    <div :if={length(@waves) > 1} class="cyber-card p-4">
      <h2 class="text-sm uppercase tracking-wider text-base-content/50 mb-2">Recent waves</h2>
      <table class="table table-sm">
        <thead>
          <tr>
            <th>Started</th><th>Kind</th><th>Status</th><th>Targets</th><th>Abort reason</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={w <- @waves}>
            <td class="font-mono text-xs">{w.inserted_at}</td>
            <td>{if w.dry_run, do: "dry run", else: "real"}</td>
            <td>{w.status}</td>
            <td class="font-mono text-xs">{w.target_key}</td>
            <td class="text-xs">{w.abort_reason}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp state_class(s) when s in ["done", "passed"], do: "badge-success"
  defp state_class(s) when s in ["aborted", "refused"], do: "badge-error"
  defp state_class("excluded"), do: "badge-ghost"
  defp state_class(_), do: "badge-info"
end

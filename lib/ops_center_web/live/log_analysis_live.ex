defmodule OpsCenterWeb.LogAnalysisLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  @refresh_ms 30_000

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket) do
          Broadcaster.subscribe(:alerts)
          Process.send_after(self(), :refresh, @refresh_ms)
        end

        {:ok,
         socket
         |> assign(page_title: "Log Analysis")
         |> assign(:active_tab, :log_analysis)
         |> assign(:selected_finding_id, nil)
         |> assign(:filter_severity, "all")
         |> assign(:filter_rule, "all")
         |> assign(:filter_scope, "all")
         |> load_data()}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    finding_id = params["id"]
    {:noreply, assign(socket, selected_finding_id: finding_id)}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, load_data(socket)}
  end

  def handle_info({:alerts, _payload}, socket) do
    {:noreply, load_data(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("acknowledge", %{"id" => id}, socket) do
    with {:ok, finding} <- LogFinding.get(id, actor: socket.assigns.current_user),
         {:ok, _} <- LogFinding.acknowledge(finding, actor: socket.assigns.current_user) do
      {:noreply, socket |> put_flash(:info, "Finding acknowledged") |> load_data()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Failed to acknowledge")}
    end
  end

  def handle_event("resolve", %{"id" => id}, socket) do
    with {:ok, finding} <- LogFinding.get(id, actor: socket.assigns.current_user),
         {:ok, _} <- LogFinding.resolve(finding, actor: socket.assigns.current_user) do
      {:noreply, socket |> put_flash(:info, "Finding resolved") |> load_data()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Failed to resolve")}
    end
  end

  def handle_event("mute", %{"id" => id}, socket) do
    with {:ok, finding} <- LogFinding.get(id, actor: socket.assigns.current_user),
         {:ok, _} <- LogFinding.mute(finding, actor: socket.assigns.current_user) do
      {:noreply, socket |> put_flash(:info, "Finding muted") |> load_data()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Failed to mute")}
    end
  end

  def handle_event("filter_severity", %{"severity" => severity}, socket) do
    {:noreply, assign(socket, filter_severity: severity)}
  end

  def handle_event("filter_rule", %{"rule" => rule}, socket) do
    {:noreply, assign(socket, filter_rule: rule)}
  end

  def handle_event("select_finding", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> assign(:selected_finding_id, id)
     |> push_patch(to: "/log-analysis/#{id}")}
  end

  def handle_event("clear_selection", _params, socket) do
    {:noreply,
     socket
     |> assign(:selected_finding_id, nil)
     |> push_patch(to: "/log-analysis")}
  end

  defp load_data(socket) do
    {:ok, findings} =
      LogFinding
      |> Ash.Query.filter(status in [:new, :acknowledged])
      |> Ash.Query.sort(detected_at: :desc)
      # authz: fleet-operator only (require_infrastructure_access in mount)
      |> Ash.read(authorize?: false)

    {:ok, all_findings} =
      LogFinding
      |> Ash.Query.sort(detected_at: :desc)
      |> Ash.Query.limit(50)
      # authz: fleet-operator only (require_infrastructure_access in mount)
      |> Ash.read(authorize?: false)

    stats = compute_stats(findings)

    selected_finding = find_selected(socket.assigns.selected_finding_id, all_findings)

    socket
    |> assign(:findings, findings)
    |> assign(:all_findings, all_findings)
    |> assign(:stats, stats)
    |> assign(:selected_finding, selected_finding)
    |> assign(:rules, unique_rules(findings))
    |> assign(:scopes, unique_scopes(findings))
  end

  defp find_selected(nil, _), do: nil

  defp find_selected(id, all) do
    Enum.find(all, &(&1.id == id))
  end

  defp compute_stats(findings) do
    %{
      total: length(findings),
      critical: count_by(findings, :critical),
      warning: count_by(findings, :warning),
      info: count_by(findings, :info)
    }
  end

  defp count_by(findings, severity) do
    Enum.count(findings, &(&1.severity == severity))
  end

  defp unique_rules(findings) do
    findings |> Enum.map(& &1.rule_name) |> Enum.uniq() |> Enum.sort()
  end

  defp unique_scopes(findings) do
    findings |> Enum.map(& &1.scope_key) |> Enum.filter(& &1) |> Enum.uniq() |> Enum.sort()
  end

  defp filtered_findings(assigns) do
    Enum.filter(assigns.findings, fn f ->
      (assigns.filter_severity == "all" or to_string(f.severity) == assigns.filter_severity) and
        (assigns.filter_rule == "all" or to_string(f.rule_name) == assigns.filter_rule)
    end)
  end

  defp severity_badge(:critical), do: {"badge-error", "CRIT"}
  defp severity_badge(:warning), do: {"badge-warning", "WARN"}
  defp severity_badge(:info), do: {"badge-info", "INFO"}
  defp severity_badge(_), do: {"badge-ghost", "???"}

  defp format_rule_name(:cron_not_run), do: "Cron Not Run"
  defp format_rule_name(:error_rate_spike), do: "Error Spike"
  defp format_rule_name(:repeated_identical_errors), do: "Repeated Errors"
  defp format_rule_name(:connection_failure), do: "Connection Fail"
  defp format_rule_name(other), do: Phoenix.Naming.humanize(to_string(other))

  defp relative_time(nil), do: "never"

  defp relative_time(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Log Analysis" subtitle="Structured Diagnostic Findings" />

    <div class="grid grid-cols-1 lg:grid-cols-3 gap-4 mb-6">
      <.la_stat_card label="Active Findings" value={@stats.total} icon="hero-magnifying-glass" />
      <.la_stat_card
        label="Critical"
        value={@stats.critical}
        icon="hero-exclamation-triangle"
        color={if @stats.critical > 0, do: "text-red-400"}
      />
      <.la_stat_card
        label="Warnings"
        value={@stats.warning}
        icon="hero-bell"
        color={if @stats.warning > 0, do: "text-yellow-400"}
      />
    </div>

    <div class="flex items-center gap-2 mb-4">
      <span class="text-xs text-base-content/40 uppercase tracking-wider">Filter:</span>
      <.filter_btn
        current={@filter_severity}
        value="all"
        label="ALL"
        event="filter_severity"
        phx_value="severity"
      />
      <.filter_btn
        current={@filter_severity}
        value="critical"
        label="CRIT"
        event="filter_severity"
        phx_value="severity"
      />
      <.filter_btn
        current={@filter_severity}
        value="warning"
        label="WARN"
        event="filter_severity"
        phx_value="severity"
      />
      <div class="w-px h-4 bg-base-300/30 mx-1"></div>
      <.filter_btn
        current={@filter_rule}
        value="all"
        label="ALL RULES"
        event="filter_rule"
        phx_value="rule"
      />
      <.filter_btn
        :for={rule <- @rules}
        current={@filter_rule}
        value={to_string(rule)}
        label={format_rule_name(rule)}
        event="filter_rule"
        phx_value="rule"
      />
    </div>

    <div class="grid grid-cols-1 lg:grid-cols-2 gap-4">
      <div class="cyber-card p-0 overflow-hidden">
        <div class="px-4 py-2 border-b border-base-300/10">
          <span class="text-xs font-bold tracking-wider text-primary uppercase">Findings</span>
        </div>
        <div
          :if={filtered_findings(assigns) == []}
          class="text-xs text-base-content/40 text-center py-8"
        >
          No active findings
        </div>
        <.finding_row
          :for={finding <- filtered_findings(assigns)}
          finding={finding}
          selected={@selected_finding_id == finding.id}
        />
      </div>

      <div :if={@selected_finding} class="cyber-card p-4 overflow-y-auto max-h-[80vh]">
        <div class="flex items-center justify-between mb-4">
          <span class="text-xs font-bold tracking-wider text-primary uppercase">
            Diagnostic Context
          </span>
          <button phx-click="clear_selection" class="btn btn-ghost btn-xs">CLOSE</button>
        </div>
        <.finding_detail finding={@selected_finding} current_user={@current_user} />
      </div>

      <div :if={!@selected_finding} class="cyber-card p-4">
        <div class="text-center text-base-content/40 py-12">
          <.icon name="hero-arrow-left" class="w-5 h-5 mb-2 opacity-30" />
          <p class="text-xs">Select a finding to view diagnostic context</p>
        </div>
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :integer, required: true
  attr :icon, :string, required: true
  attr :color, :string, default: nil

  defp la_stat_card(assigns) do
    ~H"""
    <div class="cyber-card p-4 flex items-center gap-3">
      <.icon name={@icon} class={["w-5 h-5", @color || "text-primary"]} />
      <div>
        <div class="text-xs text-base-content/40 uppercase tracking-wider">{@label}</div>
        <div class={["text-lg font-bold font-mono", @color || "text-primary"]}>{@value}</div>
      </div>
    </div>
    """
  end

  attr :finding, :map, required: true
  attr :selected, :boolean, default: false

  defp finding_row(assigns) do
    %{finding: f} = assigns
    {badge_class, badge_label} = severity_badge(f.severity)

    assigns = assign(assigns, badge_class: badge_class, badge_label: badge_label)

    ~H"""
    <button
      phx-click="select_finding"
      phx-value-id={@finding.id}
      class={[
        "w-full text-left px-4 py-3 border-b border-base-300/10 cursor-pointer transition-all duration-150",
        "hover:bg-primary/5 hover:border-l-2 hover:border-l-primary/40",
        "active:bg-primary/10 active:scale-[0.99]",
        @selected && "bg-primary/5 border-l-2 border-l-primary"
      ]}
    >
      <div class="flex items-center justify-between mb-1">
        <div class="flex items-center gap-2">
          <span class={"badge badge-xs #{@badge_class}"}>{@badge_label}</span>
          <span class="text-xs font-mono text-primary">{format_rule_name(@finding.rule_name)}</span>
          <span class="text-[0.6rem] text-base-content/30">{@finding.scope_key || "system"}</span>
        </div>
        <span class="text-[0.6rem] text-base-content/30">{relative_time(@finding.detected_at)}</span>
      </div>
      <div class="text-xs text-base-content/60 truncate">{@finding.message}</div>
    </button>
    """
  end

  attr :finding, :map, required: true
  attr :current_user, :map, required: true

  defp finding_detail(assigns) do
    ~H"""
    <div class="space-y-4">
      <div class="flex items-center gap-2">
        <span class={"badge badge-sm #{elem(severity_badge(@finding.severity), 0)}"}>
          {elem(severity_badge(@finding.severity), 1)}
        </span>
        <span class="text-xs font-mono text-primary">{format_rule_name(@finding.rule_name)}</span>
        <span class="text-xs text-base-content/30">{@finding.scope_key || "system"}</span>
      </div>

      <div class="text-sm text-base-content/80">{@finding.message}</div>

      <div class="text-[0.6rem] text-base-content/30">
        Detected: {Calendar.strftime(@finding.detected_at, "%Y-%m-%d %H:%M:%S UTC")}
      </div>

      <div class="flex gap-2">
        <button phx-click="acknowledge" phx-value-id={@finding.id} class="btn btn-xs btn-primary">
          Acknowledge
        </button>
        <button phx-click="resolve" phx-value-id={@finding.id} class="btn btn-xs btn-ghost">
          Resolve
        </button>
        <button phx-click="mute" phx-value-id={@finding.id} class="btn btn-xs btn-ghost">
          Mute
        </button>
      </div>

      <div :if={@finding.agent_context} class="mt-4">
        <h3 class="text-xs font-bold tracking-wider text-primary uppercase mb-2">Agent Context</h3>
        <div class="bg-base-300/10 rounded-lg p-3 text-xs font-mono text-base-content/70 whitespace-pre-wrap max-h-96 overflow-y-auto">
          {@finding.agent_context}
        </div>
      </div>

      <div :if={@finding.evidence && @finding.evidence != %{}} class="mt-4">
        <h3 class="text-xs font-bold tracking-wider text-primary uppercase mb-2">Evidence</h3>
        <.evidence_viewer evidence={@finding.evidence} />
      </div>
    </div>
    """
  end

  attr :evidence, :map, required: true

  defp evidence_viewer(assigns) do
    entries = Map.get(assigns.evidence, "entries", [])

    assigns = assign(assigns, entries: entries)

    ~H"""
    <div class="bg-base-300/10 rounded-lg p-3 text-xs font-mono space-y-1 max-h-60 overflow-y-auto">
      <div :if={@entries == []} class="text-base-content/30">No evidence entries</div>
      <div :for={entry <- @entries} class="flex gap-2 text-base-content/60">
        <span class="text-base-content/30 shrink-0">{entry["_time"] || "?"}</span>
        <span class={[
          "shrink-0",
          case(entry["level"]) do
            "error" -> "text-red-400"
            "warning" -> "text-yellow-400"
            _ -> "text-base-content/40"
          end
        ]}>
          {entry["level"] || "?"}
        </span>
        <span class="truncate">{entry["_msg"] || ""}</span>
      </div>
    </div>
    """
  end

  attr :current, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :event, :string, required: true
  attr :phx_value, :string, required: true

  @filter_value_attrs %{
    "severity" => :"phx-value-severity",
    "rule" => :"phx-value-rule"
  }

  defp filter_btn(assigns) do
    value_attr = Map.fetch!(@filter_value_attrs, assigns.phx_value)
    assigns = assign(assigns, :extra_attrs, [{value_attr, assigns.value}])

    ~H"""
    <button
      phx-click={@event}
      {@extra_attrs}
      class={["btn btn-xs", if(@current == @value, do: "btn-primary", else: "btn-ghost")]}
    >
      {@label}
    </button>
    """
  end
end

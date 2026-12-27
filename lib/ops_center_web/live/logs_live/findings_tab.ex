defmodule OpsCenterWeb.LogsLive.FindingsTab do
  @moduledoc """
  The Findings tab of Logs (B-5397; was the `/log-analysis` list): active
  findings from log analysis, with severity and rule filters. Each finding
  opens on its own page, `/log-analysis/:id` (`OpsCenterWeb.LogAnalysisLive`).

  Fleet operators only: `LogsLive` shows the tab only to them.
  """
  use OpsCenterWeb, :html

  alias OpsCenter.Domain.LogFinding

  require Ash.Query

  @doc "Assigns the active findings, their counts and the rule list."
  def load(socket) do
    findings =
      LogFinding
      |> Ash.Query.filter(status in [:new, :acknowledged])
      |> Ash.Query.sort(detected_at: :desc)
      # authz: fleet-operator only (LogsLive shows this tab only to them)
      |> Ash.read!(authorize?: false)

    socket
    |> assign(:findings, findings)
    |> assign(:finding_stats, %{
      total: length(findings),
      critical: Enum.count(findings, &(&1.severity == :critical)),
      warning: Enum.count(findings, &(&1.severity == :warning))
    })
    |> assign(:finding_rules, findings |> Enum.map(& &1.rule_name) |> Enum.uniq() |> Enum.sort())
    |> assign_new(:filter_severity, fn -> "all" end)
    |> assign_new(:filter_rule, fn -> "all" end)
  end

  @doc "Handles the tab's filter events."
  def handle_event("filter_severity", %{"severity" => severity}, socket), do: assign(socket, :filter_severity, severity)

  def handle_event("filter_rule", %{"rule" => rule}, socket), do: assign(socket, :filter_rule, rule)

  @doc "Severity as `{badge class, word}`; shared with the finding page."
  def severity_badge(:critical), do: {"badge-error", "Critical"}
  def severity_badge(:warning), do: {"badge-warning", "Warning"}
  def severity_badge(:info), do: {"badge-info", "Info"}
  def severity_badge(_), do: {"badge-ghost", "Unknown"}

  @doc "A rule name in words; shared with the finding page."
  def rule_label(:cron_not_run), do: "Cron did not run"
  def rule_label(:error_rate_spike), do: "Error spike"
  def rule_label(:repeated_identical_errors), do: "Repeated errors"
  def rule_label(:connection_failure), do: "Connection failure"
  def rule_label(other), do: OpsCenterWeb.Labels.status(other)

  defp relative(nil), do: "never"

  defp relative(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "just now"
      diff < 3600 -> "#{div(diff, 60)} min ago"
      diff < 86_400 -> "#{div(diff, 3600)} h ago"
      true -> "#{div(diff, 86_400)} days ago"
    end
  end

  defp visible(findings, severity, rule) do
    Enum.filter(findings, fn f ->
      (severity == "all" or to_string(f.severity) == severity) and
        (rule == "all" or to_string(f.rule_name) == rule)
    end)
  end

  attr :findings, :list, required: true
  attr :stats, :map, required: true
  attr :rules, :list, required: true
  attr :filter_severity, :string, required: true
  attr :filter_rule, :string, required: true

  def tab(assigns) do
    assigns =
      assign(
        assigns,
        :shown,
        visible(assigns.findings, assigns.filter_severity, assigns.filter_rule)
      )

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-4 mb-6">
      <div class="cyber-card p-4">
        <div class="text-xs text-base-content/70 uppercase tracking-wider">Active findings</div>
        <div class="text-lg font-bold font-mono text-primary">{@stats.total}</div>
      </div>
      <div class="cyber-card p-4">
        <div class="text-xs text-base-content/70 uppercase tracking-wider">Critical</div>
        <div class={[
          "text-lg font-bold font-mono",
          (@stats.critical > 0 && "text-error") || "text-primary"
        ]}>
          {@stats.critical}
        </div>
      </div>
      <div class="cyber-card p-4">
        <div class="text-xs text-base-content/70 uppercase tracking-wider">Warnings</div>
        <div class={[
          "text-lg font-bold font-mono",
          (@stats.warning > 0 && "text-warning") || "text-primary"
        ]}>
          {@stats.warning}
        </div>
      </div>
    </div>

    <div class="flex flex-wrap items-center gap-2 mb-4">
      <span class="text-sm text-base-content/70">Severity:</span>
      <button
        :for={{value, label} <- [{"all", "All"}, {"critical", "Critical"}, {"warning", "Warning"}]}
        phx-click="filter_severity"
        phx-value-severity={value}
        class={["btn btn-xs", (@filter_severity == value && "btn-primary") || "btn-ghost"]}
      >
        {label}
      </button>
      <span class="text-sm text-base-content/70 ml-3">Rule:</span>
      <button
        phx-click="filter_rule"
        phx-value-rule="all"
        class={["btn btn-xs", (@filter_rule == "all" && "btn-primary") || "btn-ghost"]}
      >
        All
      </button>
      <button
        :for={rule <- @rules}
        phx-click="filter_rule"
        phx-value-rule={rule}
        class={["btn btn-xs", (@filter_rule == to_string(rule) && "btn-primary") || "btn-ghost"]}
      >
        {rule_label(rule)}
      </button>
    </div>

    <div class="cyber-card p-0 overflow-hidden">
      <.link
        :for={f <- @shown}
        navigate={"/log-analysis/#{f.id}"}
        class="block px-4 py-3 border-b border-base-300/10 hover:bg-primary/5"
      >
        <div class="flex flex-wrap items-center justify-between gap-2 mb-1">
          <div class="flex items-center gap-2">
            <span class={"badge badge-sm #{elem(severity_badge(f.severity), 0)}"}>
              {elem(severity_badge(f.severity), 1)}
            </span>
            <span class="text-sm font-mono text-primary">{rule_label(f.rule_name)}</span>
            <span class="text-xs text-base-content/70">{f.scope_key || "system"}</span>
          </div>
          <span class="text-xs text-base-content/70">{relative(f.detected_at)}</span>
        </div>
        <div class="text-sm text-base-content/80 truncate">{f.message}</div>
      </.link>
      <.empty_state
        :if={@shown == []}
        message="No active findings."
        icon_name="hero-magnifying-glass"
      />
    </div>
    """
  end
end

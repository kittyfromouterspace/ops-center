defmodule OpsCenterWeb.OpsComponents do
  @moduledoc """
  Core-only components: deployment progress and the pipeline step tracker.

  Everything generic (status badges, page headers, cards, tables, buttons,
  times) comes from `ops-center-ui` (B-5403); do not add copies here.
  """

  use Phoenix.Component

  import OpsCenter.Ui.CyberComponents, only: [status_badge: 1]

  # ── Deployment Progress ───────────────────────────────────────────────

  attr :deployment, :map, required: true
  attr :telemetry_steps, :list, default: []

  def deployment_progress(assigns) do
    assigns =
      assign(
        assigns,
        :progress,
        case assigns.deployment.status do
          :pending -> 10
          :building -> 40
          :deploying -> 70
          :completed -> 100
          :failed -> 100
          :rolled_back -> 100
          _ -> 0
        end
      )

    ~H"""
    <div class="cyber-card p-3">
      <div class="flex items-center gap-3">
        <div class="flex-1">
          <div class="flex justify-between text-xs mb-2">
            <span class="font-bold tracking-wider text-primary">{@deployment.version}</span>
            <.status_badge status={@deployment.status} />
          </div>
          <progress
            class={[
              "progress w-full",
              @deployment.status == :failed && "progress-error",
              @deployment.status == :completed && "progress-success",
              @deployment.status in [:building, :deploying, :pending] && "progress-info"
            ]}
            value={@progress}
            max="100"
          />
        </div>
      </div>
    </div>
    """
  end

  # ── Step Tracker ─────────────────────────────────────────────────────

  attr :steps, :list, required: true
  attr :class, :string, default: nil

  @doc """
  Renders a pipeline step tracker showing build/deploy progress.

  Each step in `steps` is a map with:
    - `step` — step name
    - `phase` — "build" or "deploy"
    - `status` — :pending, :running, :completed, :failed
    - `duration_ms` — elapsed time (nil if not started/completed)
  """
  def step_tracker(assigns) do
    ~H"""
    <div class={["cyber-card p-4", @class]}>
      <div class="space-y-1">
        <%= for s <- @steps do %>
          <div :if={s.status == :phase_transition} class="flex items-center gap-2 py-2">
            <div class="flex-1 border-t border-warning/30"></div>
            <span class="text-xs font-mono uppercase tracking-wider text-warning px-2">
              {s.step}
            </span>
            <div class="flex-1 border-t border-warning/30"></div>
          </div>
          <div :if={s.status != :phase_transition} class="flex items-center gap-3 font-mono text-xs">
            <div class={[
              "w-5 h-5 rounded flex items-center justify-center flex-shrink-0 text-xs",
              s.status == :completed && "bg-success/20 text-success",
              s.status == :running && "bg-info/20 text-info animate-pulse",
              s.status == :failed && "bg-error/20 text-error",
              s.status == :pending && "bg-base-content/5 text-base-content/70"
            ]}>
              <span :if={s.status == :completed}>&#10003;</span>
              <span :if={s.status == :running}>&#9654;</span>
              <span :if={s.status == :failed}>&#10007;</span>
              <span :if={s.status == :pending}>&#8226;</span>
            </div>
            <span class={[
              "flex-1 uppercase tracking-wider",
              s.status == :completed && "text-success/80",
              s.status == :running && "text-info",
              s.status == :failed && "text-error",
              s.status == :pending && "text-base-content/70"
            ]}>
              <span class="text-base-content/70 mr-1">{s.phase}:</span>{s.step}
            </span>
            <span :if={s.duration_ms} class="text-base-content/70 tabular-nums">
              {format_duration(s.duration_ms)}
            </span>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp format_duration(ms) when ms < 1_000, do: "#{ms}ms"
  defp format_duration(ms) when ms < 60_000, do: "#{Float.round(ms / 1_000, 1)}s"
  defp format_duration(ms), do: "#{div(ms, 60_000)}m #{rem(div(ms, 1_000), 60)}s"
end

defmodule OpsCenter.Agent.Deferrals do
  @moduledoc """
  B-3224: stop the weekly re-ack loop on human-owned alerts.

  An ack is a 7-day snooze; re-muted twice inside one ack window — before the
  previous mute even expired — the alert is being silenced, not handled. This
  module keeps that countable and files ONE deduplicated human finding when
  an agent has executed two acks on an alert within the trailing ack window
  without a recorded deferral.

  B-3464 correction: the count is EXECUTED acks only, inside the trailing
  window of one max ack duration (`Alert.max_ack_days/0`). The original
  all-time count over every ack proposal — executed or not — made any alert
  acked twice in its life a permanent loop, which froze the by-design weekly
  re-check cycle of `NoFixAck`/`StandingHumanAck` (the 2026-W50 board: eleven
  pending weekly acks, all vetoed by acks from previous months). The healthy
  cadence — re-ack as the previous ack EXPIRES — never has more than one
  executed ack inside the trailing window, so it passes; a real loop
  (re-muting early, repeatedly) trips on the third.
  """

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.AgentFindingFile
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertDeferral

  require Ash.Query

  @ack_tool "acknowledge_alert"
  @reack_limit 2

  @doc "Active deferrals (soonest review first)."
  def active do
    case AlertDeferral.active(authorize?: false) do
      {:ok, rows} -> rows
      _ -> []
    end
  rescue
    _ -> []
  end

  @doc "Whether `{alert_type, scope_key}` is actively deferred."
  def deferred?(alert_type, scope_key) do
    type = to_string(alert_type)

    Enum.any?(active(), fn d ->
      d.alert_type == type and d.scope_key == scope_key
    end)
  end

  @doc "Whether an alert row is actively deferred."
  def deferred?(%Alert{} = alert) do
    deferred?(alert.alert_type, alert.service_name)
  end

  def deferred?(_), do: false

  @doc "A proposal's alert is deferred — used by AutoApprove before it acks."
  def deferred_proposal?(tool_args) when is_map(tool_args) do
    id = Map.get(tool_args, "alert_id") || Map.get(tool_args, :alert_id)

    case id && Ash.get(Alert, id, authorize?: false) do
      {:ok, alert} -> deferred?(alert)
      _ -> false
    end
  rescue
    _ -> false
  end

  def deferred_proposal?(_), do: false

  @doc """
  Executed acks for one alert within the trailing ack window (one max ack
  duration). Pending, rejected and expired-window acks are not loop
  evidence — see the moduledoc.
  """
  def reack_count(alert_id) do
    since = DateTime.shift(DateTime.utc_now(), second: -window_seconds())

    case AgentActionProposal
         |> Ash.Query.filter(tool_name == @ack_tool and status == ^:executed and executed_at > ^since)
         |> Ash.read(
           authorize?: false,
           page: false
         ) do
      {:ok, proposals} ->
        Enum.count(proposals, fn p ->
          id = Map.get(p.tool_args || %{}, "alert_id") || Map.get(p.tool_args || %{}, :alert_id)
          to_string(id) == to_string(alert_id)
        end)

      _ ->
        0
    end
  rescue
    _ -> 0
  end

  @doc "True once an alert has been executed-acked twice inside one ack window."
  def loop?(alert_id), do: reack_count(alert_id) >= @reack_limit

  defp window_seconds, do: Alert.max_ack_days() * 86_400

  @doc """
  File one deduplicated human finding for an alert stuck in the ack loop.
  `AgentFindingFile` dedups on `{trigger_type, trigger_id}`, so repeated calls
  after each ack produce exactly one backlog item.
  """
  def escalate_if_looping(alert) do
    if loop?(alert.id) and not deferred?(alert) do
      AgentFindingFile
      |> Ash.ActionInput.for_action(:file, %{
        trigger_type: "ack_loop",
        trigger_id: alert.id,
        title: "Human-owned alert re-acked twice: #{alert.alert_type} on #{alert.service_name}",
        summary:
          "The agent executed two acks on this alert within one ack window " <>
            "(#{Alert.max_ack_days()} days) without a recorded decision. A third ack would " <>
            "hide the problem rather than resolve it. Message: #{alert.message}",
        recommended_action:
          "Record a decision with `defer_alert` (decision, owner, review_by), or remediate " <>
            "the alert. Repeated acks must not be used as a closure.",
        severity: "warning"
      })
      |> Ash.run_action(authorize?: false)
    else
      :ok
    end
  rescue
    _ -> :ok
  end
end

defmodule OpsCenter.Agent.NoFixAck do
  @moduledoc """
  The one agent acknowledgement that may last a week and be approved by policy
  (2026-10-03): muting a `dep_vulnerable` alert whose advisory has NO fix the
  coder can apply.

  the coding-agent service's DepFixes ledger records an advisory as `no_fix` only on evidence
  — the update tool resolved the package unchanged on a clean resolve, or a
  pushed branch left it unmoved (no fixed release in range, or the fix is a
  major bump). Those alerts stayed red indefinitely (9 of 29 active on
  2026-10-03), training everyone to ignore the dependency board.

  An eligible proposal is narrow on every axis:

    * `tool_name` is `acknowledge_alert`;
    * `tool_args.reason_code` is `"dep_no_fix"`;
    * `tool_args.alert_id` names an existing, not-resolved `dep_vulnerable` alert.

  Such a proposal is approved by policy (`AutoApprove`, any mode but `:off`;
  `ack_no_fix: false` in the config switches it off) and may acknowledge for up
  to `max_minutes/0` — just under `Alert.max_ack_days/0` — instead of the
  30-minute agent cap. The ack expires on its own, the alert returns, and the
  ledger hands the advisory to a coder again: a weekly re-check for an
  upstream release, not a permanent mute. Every other acknowledgement keeps
  the 30-minute cap and a human approval.
  """

  alias OpsCenter.Agent.Deferrals
  alias OpsCenter.Domain.Alert

  @reason_code "dep_no_fix"

  @doc "The `reason_code` that marks a no-fix acknowledgement."
  def reason_code, do: @reason_code

  @doc "Longest acknowledgement, in minutes (10 below the alert's own 7-day cap)."
  def max_minutes, do: Alert.max_ack_days() * 24 * 60 - 10

  @doc "True for an eligible no-fix acknowledgement (reads the alert; never raises)."
  @spec eligible?(String.t() | atom(), map() | nil) :: boolean()
  def eligible?(tool_name, %{} = args) do
    # B-3464: the eligibility evidence is EITHER the agent's tag OR the
    # ledger's recorded verdict on the alert — the triage IS the safety, and
    # the SRE's handoff acks arrive untagged. What must never pass: an alert
    # with NEITHER (untriaged) — it stays a human decision until triaged.
    with "acknowledge_alert" <- to_string(tool_name),
         id when is_binary(id) <- arg(args, "alert_id", :alert_id),
         {:ok, %{alert_type: :dep_vulnerable, status: status} = alert}
         when status != :resolved <- Alert.get(id, authorize?: false),
         # B-3221: only "no fixed release" gets the weekly policy ack. A
         # major-bump fix is real coder work and keeps the normal ack cap.
         verdict when is_binary(verdict) and verdict != "major_required" <-
           Map.get(alert.metadata || %{}, "dep_fix_verdict") ||
             arg(args, "reason_code", :reason_code),
         # B-3224: a recorded decision replaces the weekly no-fix ack.
         false <- Deferrals.deferred?(alert),
         false <- Deferrals.loop?(id) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def eligible?(_tool_name, _args), do: false

  defp arg(args, key, atom_key), do: Map.get(args, key) || Map.get(args, atom_key)
end

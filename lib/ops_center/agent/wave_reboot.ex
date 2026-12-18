defmodule OpsCenter.Agent.WaveReboot do
  @moduledoc """
  B-3046 (B-3041 slice 5): one human approval per reboot WAVE, not per host.

  A real wave (`Maintenance.RebootWave`) first raises a single `reboot_wave`
  proposal that names every host it will reboot and in what order. It is
  guarded (a human approves it on /approvals) and never dispatched: it is the
  wave's gate. Once a HUMAN approves it, this rule lets `AutoApprove` approve the
  wave's own per-host `reboot_host` proposals.

  A `reboot_host` proposal is eligible only when ALL hold, re-checked at dispatch
  (`AutoApprove.policy_approved?/1`), so a wave that aborted, finished, or lost
  its approval falls back to a human at once:

    * it is a real reboot (`dry_run` not true) carrying a `wave_id`;
    * that wave is ACTIVE and not a dry run;
    * its `reboot_wave` approval proposal is `:approved` — by a person, never by
      policy (`AutoApprove.approver/0`): policy may not approve itself into a
      reboot;
    * the server is one of the wave's hosts, in a state the wave is actually
      walking (`pending` / `awaiting_approval`), and of `host_type` server.

  The Dispatcher's fences still run at dispatch (recomputed plan, fleet lease,
  `REBOOT_RUNG_MODE`). `AutoApprove` honours `wave_reboot: false`.
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.RebootWave

  @walking ~w(pending awaiting_approval)

  @doc "True for a reboot_host proposal the wave's human approval covers (never raises)."
  @spec eligible?(String.t() | atom(), map() | nil) :: boolean()
  def eligible?(tool_name, %{} = args) do
    with "reboot_host" <- to_string(tool_name),
         false <- Map.get(args, "dry_run") == true or Map.get(args, :dry_run) == true,
         wave_id when is_binary(wave_id) <- Map.get(args, "wave_id") || Map.get(args, :wave_id),
         server when is_binary(server) <- Map.get(args, "server") || Map.get(args, :server),
         {:ok, %RebootWave{status: :active, dry_run: false} = wave} <-
           RebootWave.get(wave_id, authorize?: false),
         true <- human_approved?(wave.approval_proposal_id) do
      Enum.any?(wave.hosts, fn h ->
        h["server"] == server and h["state"] in @walking and h["host_type"] == "server"
      end)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def eligible?(_tool_name, _args), do: false

  @doc "True when the wave's `reboot_wave` gate was approved by a person."
  def human_approved?(nil), do: false

  def human_approved?(proposal_id) do
    case AgentActionProposal.get(proposal_id, authorize?: false) do
      {:ok, %{tool_name: "reboot_wave", status: status, approved_by_email: by}}
      when status in [:approved, :executed] ->
        is_binary(by) and by != "" and by != AutoApprove.approver()

      _ ->
        false
    end
  end
end

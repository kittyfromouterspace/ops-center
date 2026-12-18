defmodule OpsCenter.Agent.StandingHumanAck do
  @moduledoc """
  The second agent acknowledgement that may last a week and be approved by
  policy (2026-10-07), the sibling of `OpsCenter.Agent.NoFixAck`: muting a
  STANDING alert that only a human can clear and that has already reached one.

  Alert types such as `major_version_available` (majors are staged human
  upgrades by design) are human-owned by policy (`remediation_coverage`). Left
  active they are re-read by every agent tick and keep the board red for work
  no agent can do. An agent may acknowledge them for a week and surface them
  in a periodic "standing human work" digest instead; the ack expires, the
  alert returns, and it is re-surfaced in the next digest. Operators add
  their own human-owned types via config.

  An eligible proposal is narrow on every axis:

    * `tool_name` is `acknowledge_alert`;
    * `tool_args.reason_code` is `"standing_human"`;
    * `tool_args.alert_id` names an existing, not-resolved alert whose type is
      in `types/0` (an explicit allowlist — never the security tier);
    * the alert has been failing for more than `min_open_hours/0` (24 h), so a
      fresh incident is never muted before a human has seen it.

  Config: `config :ops_center, :standing_human_ack, types: [...],
  min_open_hours: 24`; `AutoApprove` honours `standing_human_ack: false`.
  """

  alias OpsCenter.Agent.Deferrals
  alias OpsCenter.Domain.Alert

  @reason_code "standing_human"
  @default_types [:major_version_available]

  @doc "The `reason_code` that marks a standing-human acknowledgement."
  def reason_code, do: @reason_code

  @doc "Longest acknowledgement, in minutes (10 below the alert's own 7-day cap)."
  def max_minutes, do: Alert.max_ack_days() * 24 * 60 - 10

  @doc "Alert types that may be muted this way (atoms)."
  def types, do: Keyword.get(config(), :types, @default_types)

  @doc "How long an alert must have been failing before it may be muted."
  def min_open_hours, do: Keyword.get(config(), :min_open_hours, 24)

  @doc "True for an eligible standing-human acknowledgement (reads the alert; never raises)."
  @spec eligible?(String.t() | atom(), map() | nil) :: boolean()
  def eligible?(tool_name, %{} = args) do
    # B-3464: the reason_code tag is accepted but OPTIONAL — the facts below
    # (allowlisted human-owned alert type, live, open >= min_open_hours, not
    # deferred/looped) are the actual safety. The SRE's handoff acks arrive
    # untagged and must still classify.
    with "acknowledge_alert" <- to_string(tool_name),
         id when is_binary(id) <- arg(args, "alert_id", :alert_id),
         {:ok, %{alert_type: type, status: status} = alert} when status != :resolved <-
           Alert.get(id, authorize?: false),
         true <- type in types(),
         true <- open_long_enough?(alert),
         # B-3224: a recorded decision or a second re-ack ends the loop.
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

  defp open_long_enough?(%{first_failed_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :hour) >= min_open_hours()

  defp open_long_enough?(_), do: false

  defp arg(args, key, atom_key), do: Map.get(args, key) || Map.get(args, atom_key)

  defp config, do: Application.get_env(:ops_center, :standing_human_ack, [])
end

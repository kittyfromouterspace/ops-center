defmodule OpsCenter.Domain.Alert.Validations.AckWindow do
  @moduledoc """
  B-1538: bounds an alert acknowledgement in both directions, and makes a long
  one explain itself.

  Three rules, each closing a way a mute goes wrong:

  * **It must be in the future.** A deadline in the past is not a mute, it is a
    row that reads `:acknowledged` while the next tick puts it straight back —
    the failure the operator was trying to avoid, wearing the label of the fix.
  * **It must end.** Nothing reaches further out than `max_ack_days/0`. A mute
    with no horizon is a deleted rule that still costs evaluation time.
  * **Past `reason_required_after_minutes/0` it must say why.** Under that it is
    transient silence. Over it, it is a triage verdict, and a verdict with no
    reason is re-derived from scratch by whoever meets it next — which is the
    situation this ticket was filed about.
  """
  use Ash.Resource.Validation

  alias OpsCenter.Domain.Alert

  @impl true
  def validate(changeset, _opts, _context) do
    with {:ok, until} <- fetch_until(changeset) do
      now = DateTime.utc_now()
      minutes = DateTime.diff(until, now, :second) / 60

      cond do
        minutes <= 0 ->
          error(
            :acknowledged_until,
            "must be in the future — an acknowledgement that has already expired mutes nothing"
          )

        minutes > Alert.max_ack_days() * 24 * 60 ->
          error(
            :acknowledged_until,
            "must be within #{Alert.max_ack_days()} days — every acknowledgement has to expire"
          )

        minutes > Alert.reason_required_after_minutes() and blank?(reason(changeset)) ->
          error(
            :ack_reason,
            "is required for an acknowledgement longer than " <>
              "#{Alert.reason_required_after_minutes()} minutes — say what was decided, " <>
              "and name the ticket that decided it"
          )

        true ->
          :ok
      end
    end
  end

  # An extension inherits the reason already on the row, so `extend_ack` without a
  # fresh one is still justified — by the reason the original acknowledgement gave.
  defp reason(changeset) do
    case Ash.Changeset.get_argument(changeset, :ack_reason) do
      nil -> Map.get(changeset.data, :ack_reason)
      reason -> reason
    end
  end

  defp fetch_until(changeset) do
    case Ash.Changeset.get_argument(changeset, :acknowledged_until) do
      %DateTime{} = until -> {:ok, until}
      # allow_nil?: false on the argument already rejects a missing value; this
      # clause keeps the validation from crashing on the same changeset.
      _ -> :ok
    end
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  defp error(field, message) do
    {:error, field: field, message: message}
  end
end

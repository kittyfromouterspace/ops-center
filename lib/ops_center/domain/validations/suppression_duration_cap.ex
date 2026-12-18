defmodule OpsCenter.Domain.Validations.SuppressionDurationCap do
  @moduledoc """
  Validates that alert suppression duration does not exceed the cap
  for the creating user's role (proposal §9.2).

  Caps:
    * Non-admin: 4 hours
    * Admin: 24 hours
    * 7 days: only via mix task (not enforced here — mix task bypasses)
  """

  use Ash.Resource.Validation

  alias Ash.Changeset

  @non_admin_max_hours 4
  @admin_max_hours 24

  @impl true
  def validate(changeset, _opts, context) do
    now = DateTime.utc_now()
    suppressed_until = Changeset.get_attribute(changeset, :suppressed_until)

    if is_nil(suppressed_until) do
      :ok
    else
      duration_hours = DateTime.diff(suppressed_until, now, :hour)

      # Determine max based on actor role
      max_hours = max_hours_for_context(context)

      if duration_hours > max_hours do
        {:error, field: :suppressed_until, message: "Suppression duration exceeds #{max_hours}h cap for your role"}
      else
        :ok
      end
    end
  end

  defp max_hours_for_context(context) do
    actor = Map.get(context, :actor)

    case actor do
      nil ->
        @non_admin_max_hours

      actor ->
        role = Map.get(actor, :platform_role)

        if role == :admin do
          @admin_max_hours
        else
          @non_admin_max_hours
        end
    end
  end
end

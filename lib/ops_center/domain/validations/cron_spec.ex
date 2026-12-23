defmodule OpsCenter.Domain.Validations.CronSpec do
  @moduledoc """
  B-21: a cron's schedule and time zone must be something the scheduler can
  honour (see `OpsCenter.Crons.Schedule.validate/2`), checked whenever either
  changes.
  """

  use Ash.Resource.Validation

  alias Ash.Changeset
  alias OpsCenter.Crons.Schedule

  @impl true
  def validate(changeset, _opts, _context) do
    schedule = Changeset.get_attribute(changeset, :schedule)
    timezone = Changeset.get_attribute(changeset, :timezone)

    case Schedule.validate(schedule, timezone) do
      :ok -> :ok
      {:error, message} -> {:error, field: :schedule, message: message}
    end
  end
end

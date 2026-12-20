defmodule OpsCenter.Domain.Project.Validations.ProtectSystemProject do
  @moduledoc """
  Refuses changes that would break the platform's own projects (B-5043).

  OpsCenter, the builder and the host agent are ordinary project rows with
  `system: true`. Several control-plane paths find them by slug, and their repo
  decides which code runs the fleet, so neither may change through the general
  update action, and the rows may not be destroyed. This applies to admins and
  to internal callers alike; `OpsCenter.Release.Bootstrap.register_platform/1`
  is the way to change where they are built from.
  """

  use Ash.Resource.Validation

  @identity [:slug, :repo, :branch, :artifact_source_slug, :project_type]

  @impl true
  def supports(_opts), do: [Ash.Changeset]

  @impl true
  def validate(%{data: %{system: true}, action_type: :destroy}, _opts, _context) do
    {:error, field: :system, message: "system projects cannot be deleted"}
  end

  def validate(%{data: %{system: true}} = changeset, _opts, _context) do
    case Enum.find(@identity, &Ash.Changeset.changing_attribute?(changeset, &1)) do
      nil -> :ok
      field -> {:error, field: field, message: "cannot be changed on a system project"}
    end
  end

  def validate(_changeset, _opts, _context), do: :ok
end

defmodule OpsCenter.Domain.Project.Validations.FleetSeedDeclaration do
  @moduledoc """
  B-2: refuse an invalid `FLEET_SEED_JSON` in `Project.config` when it is
  saved.

  `config/runtime.exs` decodes it with `OpsCenter.FleetSeed.decode!/1` and
  fails the boot on an invalid value, on purpose, so a bad declaration never
  seeds half a fleet. That makes the save the place to catch it: otherwise a
  typo in the config page or `set_config_key` would crash-loop the control
  plane that is needed to fix it.
  """

  use Ash.Resource.Validation

  @key "FLEET_SEED_JSON"

  @impl true
  def validate(changeset, _opts, _context) do
    with true <- Ash.Changeset.changing_attribute?(changeset, :config),
         %{@key => value} <- Ash.Changeset.get_attribute(changeset, :config) || %{},
         {:error, reason} <- decode(value) do
      {:error, field: :config, message: reason}
    else
      _ -> :ok
    end
  end

  defp decode(value) when is_binary(value) or is_nil(value), do: OpsCenter.FleetSeed.decode(value)
  defp decode(_), do: {:error, "#{@key} must be a JSON string"}
end

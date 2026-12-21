defmodule OpsCenter.Domain.ProjectFleetSeedValidationTest do
  @moduledoc """
  B-2: `FLEET_SEED_JSON` fails the ops_center boot when it is invalid, so an
  invalid value must never be saved in the first place. Otherwise one typo
  in the config page or `set_config_key` crash-loops the control plane that
  would be used to fix it.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  @valid ~s({"servers":[{"name":"server1","host_type":"server","class":"compute","capabilities":["postgres"]}]})

  setup do
    {:ok, project: Factory.create!(:project, %{slug: "control_plane"}), admin: Factory.create!(:admin)}
  end

  defp put_config(project, config),
    do: project |> Ash.Changeset.for_update(:update, %{config: config}) |> Ash.update(authorize?: false)

  test "a valid declaration is saved", %{project: project} do
    assert {:ok, updated} = put_config(project, %{"FLEET_SEED_JSON" => @valid})
    assert updated.config["FLEET_SEED_JSON"] == @valid
  end

  test "an empty value is allowed (no declaration)", %{project: project} do
    assert {:ok, _} = put_config(project, %{"FLEET_SEED_JSON" => ""})
  end

  test "an invalid declaration is refused with the reason", %{project: project} do
    for bad <- [
          "{not json",
          ~s({"servers":[{"name":"s1","class":"c","host_type":"metal"}]}),
          ~s({"sevrers":[]})
        ] do
      assert {:error, error} = put_config(project, %{"FLEET_SEED_JSON" => bad})
      assert Exception.message(error) =~ "FLEET_SEED_JSON"
    end

    assert Ash.get!(Project, project.id, authorize?: false).config["FLEET_SEED_JSON"] == nil
  end

  test "set_config_key refuses it too", %{admin: admin} do
    assert {:error, error} =
             FleetControl
             |> Ash.ActionInput.for_action(
               :set_config_key,
               %{project: "control_plane", key: "FLEET_SEED_JSON", value: "{not json"},
               actor: admin
             )
             |> Ash.run_action()

    assert inspect(error) =~ "FLEET_SEED_JSON"
  end

  test "other config keys are not affected", %{project: project} do
    assert {:ok, _} = put_config(project, %{"SOME_TOGGLE" => "{not json"})
  end
end

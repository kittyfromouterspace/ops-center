defmodule OpsCenter.Domain.FleetControlResourcesTest do
  @moduledoc """
  B-5130: an admin changes a project's VM resources over MCP, bounded and
  grow-only for disk, instead of the settings form or a hand-written update.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user)

    project =
      Factory.create!(:project, %{
        slug: "addon_app",
        cpu_units: 1,
        memory_mb: 4096,
        disk_size_mb: 512
      })

    {:ok, admin: admin, user: user, project: project}
  end

  defp run(params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(:set_project_resources, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp reload(slug), do: Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)

  test "a non-admin is refused", %{user: user} do
    assert {:error, %Forbidden{}} = run(%{project: "addon_app", disk_size_mb: 8192}, user)
    assert reload("addon_app").disk_size_mb == 512
  end

  test "changes the given fields and reports old -> new", %{admin: admin} do
    assert {:ok, msg} =
             run(%{project: "addon_app", disk_size_mb: 8192, cpu_units: 2}, admin)

    assert msg =~ "disk_size_mb 512 -> 8192"
    assert msg =~ "cpu_units 1 -> 2"
    refute msg =~ "memory_mb"

    p = reload("addon_app")
    assert {p.disk_size_mb, p.cpu_units, p.memory_mb} == {8192, 2, 4096}
  end

  test "memory can go down", %{admin: admin} do
    assert {:ok, msg} = run(%{project: "addon_app", memory_mb: 2048}, admin)
    assert msg =~ "memory_mb 4096 -> 2048"
    assert reload("addon_app").memory_mb == 2048
  end

  test "an unchanged value is reported, not an error", %{admin: admin} do
    assert {:ok, msg} = run(%{project: "addon_app", cpu_units: 1}, admin)
    assert msg =~ "unchanged"
  end

  test "nothing to change is refused", %{admin: admin} do
    assert {:error, error} = run(%{project: "addon_app"}, admin)
    assert Exception.message(error) =~ "at least one"
  end

  test "values out of bounds are refused", %{admin: admin} do
    for params <- [
          %{cpu_units: 0},
          %{cpu_units: 33},
          %{memory_mb: 64},
          %{memory_mb: 131_073},
          %{disk_size_mb: 262_145}
        ] do
      assert {:error, error} = run(Map.put(params, :project, "addon_app"), admin)
      assert Exception.message(error) =~ "between"
    end

    p = reload("addon_app")
    assert {p.disk_size_mb, p.cpu_units, p.memory_mb} == {512, 1, 4096}
  end

  test "disk cannot shrink", %{admin: admin} do
    {:ok, _} = run(%{project: "addon_app", disk_size_mb: 8192}, admin)

    assert {:error, error} = run(%{project: "addon_app", disk_size_mb: 4096}, admin)
    assert Exception.message(error) =~ "grow-only"
    assert reload("addon_app").disk_size_mb == 8192
  end

  test "a refused field leaves the others unchanged too", %{admin: admin} do
    assert {:error, _} = run(%{project: "addon_app", cpu_units: 2, disk_size_mb: 256}, admin)
    assert reload("addon_app").cpu_units == 1
  end

  test "an unknown project is an error", %{admin: admin} do
    assert {:error, error} = run(%{project: "nope", cpu_units: 2}, admin)
    assert Exception.message(error) =~ "nope"
  end

  describe "sidecar_path (B-18)" do
    test "sets a zvol path and reports old -> new", %{admin: admin} do
      assert {:ok, msg} =
               run(%{project: "addon_app", sidecar_path: "/dev/zvol/rpool/agent/home"}, admin)

      assert msg =~ "sidecar_path none -> /dev/zvol/rpool/agent/home"
      assert reload("addon_app").sidecar_path == "/dev/zvol/rpool/agent/home"
    end

    test "none clears it", %{admin: admin} do
      {:ok, _} = run(%{project: "addon_app", sidecar_path: "/dev/zvol/rpool/agent/home"}, admin)
      assert {:ok, msg} = run(%{project: "addon_app", sidecar_path: "none"}, admin)
      assert msg =~ "sidecar_path /dev/zvol/rpool/agent/home -> none"
      assert reload("addon_app").sidecar_path == nil
    end

    test "only host zvols with plain names are accepted", %{admin: admin} do
      for bad <- [
            "/dev/sda",
            "/dev/vdb",
            "/dev/zvol/",
            "/dev/zvol/rpool",
            "/dev/zvol/rpool/../../sda",
            "/dev/zvol/rpool/a b",
            "/dev/zvol/rpool/x;rm",
            "rpool/agent/home"
          ] do
        assert {:error, error} = run(%{project: "addon_app", sidecar_path: bad}, admin)
        assert Exception.message(error) =~ "/dev/zvol/"
      end

      assert reload("addon_app").sidecar_path == nil
    end

    test "a path another project holds is refused", %{admin: admin} do
      Factory.create!(:project, %{slug: "other_app", sidecar_path: "/dev/zvol/rpool/build/cache"})

      assert {:error, error} =
               run(%{project: "addon_app", sidecar_path: "/dev/zvol/rpool/build/cache"}, admin)

      assert Exception.message(error) =~ "other_app"
      assert reload("addon_app").sidecar_path == nil
    end

    test "a path another project's placement holds is refused", %{admin: admin} do
      other = Factory.create!(:project, %{slug: "placed_app"})

      OpsCenter.Domain.Placement.create!(
        %{
          project_id: other.id,
          server_name: "server1",
          name: "default",
          sidecar_path: "/dev/zvol/rpool/scratch/x"
        },
        authorize?: false
      )

      assert {:error, error} =
               run(%{project: "addon_app", sidecar_path: "/dev/zvol/rpool/scratch/x"}, admin)

      assert Exception.message(error) =~ "placed_app"
    end

    test "setting the same path again is unchanged", %{admin: admin} do
      {:ok, _} = run(%{project: "addon_app", sidecar_path: "/dev/zvol/rpool/agent/home"}, admin)

      assert {:ok, msg} =
               run(%{project: "addon_app", sidecar_path: "/dev/zvol/rpool/agent/home"}, admin)

      assert msg =~ "unchanged"
    end
  end
end

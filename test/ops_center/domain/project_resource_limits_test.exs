defmodule OpsCenter.Domain.ProjectResourceLimitsTest do
  @moduledoc """
  B-5396: the mission settings form let a negative memory size, a port above
  65535 and a health path without a leading slash reach the database. The
  resource refuses them, with a message a person can act on.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  defp save(project, attrs), do: Ash.update(project, attrs, action: :update, authorize?: false)

  defp messages({:error, error}), do: Enum.map(error.errors, &{&1.field, &1.message})

  setup do
    %{project: Factory.create!(:project)}
  end

  test "memory, disk and CPU must be 1 or more", %{project: p} do
    for field <- [:memory_mb, :disk_size_mb, :cpu_units], value <- [-5, 0] do
      assert {field, "must be 1 or more"} in messages(save(p, %{field => value}))
    end

    assert {:ok, %{memory_mb: 256}} = save(p, %{memory_mb: 256})
  end

  test "port must be a TCP port", %{project: p} do
    for value <- [0, -1, 65_536, 99_999] do
      assert {:port, "must be between 1 and 65535"} in messages(save(p, %{port: value}))
    end

    assert {:ok, %{port: 65_535}} = save(p, %{port: 65_535})
  end

  test "health path must start with a slash and hold no spaces", %{project: p} do
    for value <- ["health", "http://example.com/health", "/he alth"] do
      assert {:health_path, "must start with / and contain no spaces"} in messages(save(p, %{health_path: value}))
    end

    assert {:ok, %{health_path: "/up?probe=1"}} = save(p, %{health_path: "/up?probe=1"})
  end

  test "create refuses the same values" do
    attrs = Factory.build(:project, %{memory_mb: -5, port: 99_999, health_path: "health"})

    result =
      Project |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create()

    assert {:memory_mb, "must be 1 or more"} in messages(result)
    assert {:port, "must be between 1 and 65535"} in messages(result)
    assert {:health_path, "must start with / and contain no spaces"} in messages(result)
  end

  test "a mission that already holds a bad value can still be changed elsewhere", %{project: p} do
    OpsCenter.Repo.query!("UPDATE projects SET memory_mb = -5 WHERE id = $1", [
      Ecto.UUID.dump!(p.id)
    ])

    stale = Project.get!(p.id, authorize?: false)

    assert {:ok, %{branch: "release"}} = save(stale, %{branch: "release"})
  end
end

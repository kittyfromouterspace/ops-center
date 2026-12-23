defmodule OpsCenterWeb.SidebarRunningVersionTest do
  @moduledoc "B-5229: the sidebar footer shows the running release under the operator block."
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Factory
  alias OpsCenter.RunningVersion

  setup do
    previous = System.get_env("ARTIFACT_HASH")
    RunningVersion.reset_cache()

    on_exit(fn ->
      if previous,
        do: System.put_env("ARTIFACT_HASH", previous),
        else: System.delete_env("ARTIFACT_HASH")

      RunningVersion.reset_cache()
    end)
  end

  test "a signed-in operator sees the release tag and commit", %{conn: conn} do
    project = Factory.create!(:project)
    hash = String.pad_trailing("f57d0e03452e", 64, "0")

    BuildArtifact.create!(
      %{
        project_id: project.id,
        status: :ready,
        artifact_hash: hash,
        source_ref: String.pad_trailing("9c46699f", 40, "c"),
        release_tag: "v1.1.33"
      },
      authorize?: false
    )

    System.put_env("ARTIFACT_HASH", hash)

    {:ok, view, _html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/")

    assert has_element?(
             view,
             ~s([data-running-version][title="artifact f57d0e03452e"]),
             "v1.1.33 · 9c46699f"
           )
  end

  test "without an artifact (dev) it says dev", %{conn: conn} do
    System.delete_env("ARTIFACT_HASH")

    {:ok, view, _html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/")

    assert has_element?(view, "[data-running-version]", "dev")
  end
end

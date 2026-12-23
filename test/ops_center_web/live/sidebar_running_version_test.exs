defmodule OpsCenterWeb.SidebarRunningVersionTest do
  @moduledoc "B-5229: the sidebar footer shows the running release under the operator block."
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenter.RunningVersion

  # The cache is global: set it rather than the process environment, which
  # tests running in parallel share.
  setup do
    on_exit(&RunningVersion.reset_cache/0)
  end

  defp sidebar(conn) do
    {:ok, view, _html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/")

    view
  end

  test "a signed-in operator sees the release tag and commit", %{conn: conn} do
    RunningVersion.put_cache(%{
      tag: "v1.1.33",
      commit: String.pad_trailing("9c46699f", 40, "c"),
      artifact: "f57d0e03452e"
    })

    assert has_element?(
             sidebar(conn),
             ~s([data-running-version][title="artifact f57d0e03452e"]),
             "v1.1.33 · 9c46699f"
           )
  end

  test "without an artifact (dev) it says dev", %{conn: conn} do
    RunningVersion.put_cache(%{tag: nil, commit: nil, artifact: nil})
    assert has_element?(sidebar(conn), "[data-running-version]", "dev")
  end
end

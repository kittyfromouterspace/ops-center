defmodule OpsCenterWeb.PlainLanguageSweepTest do
  @moduledoc """
  B-5402 sweep: no all-caps "THING // detail" messages left in the UI, and a
  user who sees only their own missions is not told they see every mission.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  @web Path.expand("../../lib/ops_center_web", __DIR__)

  defp sources do
    Path.wildcard(Path.join(@web, "**/*.{ex,heex}"))
  end

  defp hits(regex) do
    for path <- sources(),
        {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
        not String.starts_with?(String.trim_leading(line), "#"),
        Regex.match?(regex, line),
        do: "#{Path.relative_to(path, @web)}:#{n}: #{String.trim(line)}"
  end

  test "no all-caps flash or message with ' // '" do
    assert hits(~r/"[A-Z][A-Z ]{4,} \/\/ /) == []
  end

  test "no empty state written as 'thing // detail'" do
    assert hits(~r/message="[^"]* \/\/ /) == []
  end

  describe "a user who sees only their missions" do
    setup do
      prev = Application.get_env(:ops_center, :user_role_scope)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:ops_center, :user_role_scope, prev),
          else: Application.delete_env(:ops_center, :user_role_scope)
      end)

      Application.delete_env(:ops_center, :user_role_scope)
      project = Factory.create!(:project)
      user = Factory.create!(:user, %{platform_role: :user})

      ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: :member},
        authorize?: false
      )

      %{user: user}
    end

    test "Deployments says 'your missions'", %{conn: conn, user: user} do
      {:ok, _view, html} = conn |> log_in_user(user) |> live(~p"/deployments")
      refute html =~ "every mission"
      assert html =~ "your missions"
    end

    test "Logs says 'your missions'", %{conn: conn, user: user} do
      {:ok, _view, html} = conn |> log_in_user(user) |> live(~p"/logs")
      refute html =~ "every mission"
      assert html =~ "your missions"
    end
  end
end

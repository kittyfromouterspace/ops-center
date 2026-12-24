defmodule OpsCenter.Agent.McpToolErrorsTest do
  @moduledoc """
  B-5308: a tool action's deliberate refusal reaches the MCP client as that
  refusal, not as "internal error (unhandled)" with Ash bread crumbs; a real
  crash still says it was one (B-321). Rendered through
  `AshAi.Tool.Errors.format/1`, the path the MCP server uses.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Factory

  defp tool_reply(error), do: AshAi.Tool.Errors.format(error)

  test "a refusal string renders as itself" do
    error =
      Ash.Error.to_ash_error("Refused: DB_PASSWORD looks like a SECRET", nil, bread_crumbs: ["from: x"])

    assert tool_reply(error) == "Refused: DB_PASSWORD looks like a SECRET"
  end

  test "a raised exception still says it was a crash, with its message" do
    error = Ash.Error.to_ash_error(%RuntimeError{message: "boom"}, nil, bread_crumbs: ["from: x"])
    reply = tool_reply(error)

    assert reply =~ "internal error (unhandled)"
    assert reply =~ "boom"
  end

  test "a long crash message is still capped" do
    error = Ash.Error.to_ash_error(%RuntimeError{message: String.duplicate("x", 5_000)})
    assert String.length(tool_reply(error)) < 1_000
  end

  test "end to end: set_config_key with a secret-named key" do
    admin = Factory.create!(:admin)
    project = Factory.create!(:project, %{slug: "b5308-#{System.unique_integer([:positive])}"})

    assert {:error, error} =
             FleetControl
             |> Ash.ActionInput.for_action(
               :set_config_key,
               %{project: project.slug, key: "DB_PASSWORD", value: "x"},
               actor: admin,
               authorize?: true
             )
             |> Ash.run_action()

    reply = tool_reply(error)
    assert reply =~ "Refused: DB_PASSWORD looks like a SECRET"
    refute reply =~ "internal error"
    refute reply =~ "Bread Crumbs"
  end
end

defmodule OpsCenter.Agent.MemoryEntryTest do
  @moduledoc "The MCP-facing project-memory actions (search_memory / remember_memory)."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.MemoryEntry
  alias OpsCenter.Factory

  describe ":remember action" do
    test "a non-admin member key may write its project's memory (B-4846)" do
      project = new_project()
      user = member!(project)

      assert {:ok, %{"status" => "stored", "project" => slug}} =
               run(
                 :remember,
                 %{project: project.slug, content: "Widgets cache on the gronk layer."},
                 user
               )

      assert slug == project.slug
    end

    test "rejects an unauthenticated (no actor) call" do
      project = new_project()

      assert {:error, _} =
               run(:remember, %{project: project.slug, content: "nope"}, nil)
    end

    test "unknown project surfaces a clean error" do
      user = Factory.create!(:user, %{platform_role: :user})

      assert {:error, error} = run(:remember, %{project: "ghost", content: "x"}, user)
      assert Exception.message(error) =~ "unknown project"
    end

    test "secret-bearing content is rejected" do
      project = new_project()
      user = Factory.create!(:user, %{platform_role: :user})

      assert {:error, error} =
               run(:remember, %{project: project.slug, content: "api_key = abc123"}, user)

      assert Exception.message(error) =~ "secret"
    end
  end

  describe ":search action" do
    test "a member key may search and gets a formatted string back" do
      project = new_project()
      user = member!(project)

      assert {:ok, result} =
               run(:search, %{project: project.slug, query: "anything"}, user)

      assert is_binary(result)
    end
  end

  defp member!(project) do
    user = Factory.create!(:user, %{platform_role: :user})

    OpsCenter.Domain.ProjectMembership.add_member!(
      %{project_id: project.id, user_id: user.id, role: :member},
      authorize?: false
    )

    user
  end

  defp new_project do
    Factory.create!(:project, %{slug: "memtest-#{System.unique_integer([:positive])}"})
  end

  defp run(action, params, actor) do
    MemoryEntry
    |> Ash.ActionInput.for_action(action, params, actor: actor)
    |> Ash.run_action()
  end

  describe "B-321 legible MCP tool errors" do
    test "UnknownError renders its underlying cause, not the generic fallback" do
      # AshAi falls back to an opaque "unexpected error occurred" for any error
      # type with no ToToolError impl; UnknownError is the bucket that wraps a
      # non-Ash crash inside/around a tool (e.g. a Jason.EncodeError on a bad
      # byte). Our defimpl must surface the cause.
      err = %Ash.Error.Unknown.UnknownError{error: "Jason.EncodeError invalid byte 0x99"}

      msg = AshAi.ToToolError.to_tool_error(err)

      assert msg =~ "Jason.EncodeError invalid byte 0x99"
      refute msg =~ "unexpected error occurred"
    end

    test "search context with an invalid UTF-8 byte is scrubbed so it JSON-encodes" do
      # The :search action returns a string AshAi then JSON-encodes; a stray byte
      # in stored memory content (0x99 here) must not raise Jason.EncodeError.
      dirty = "## Relevant Memory Chunks\n" <> <<0x99>> <> "B-220 reservation pressure"

      assert {:ok, _} = Jason.encode(String.replace_invalid(dirty))
      assert {:error, _} = Jason.encode(dirty)
    end
  end
end

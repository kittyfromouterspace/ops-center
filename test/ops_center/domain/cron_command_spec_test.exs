defmodule OpsCenter.Domain.CronCommandSpecTest do
  @moduledoc """
  B-44: declaring a command cron (kind B). The argv is a list, never a shell
  string; an HTTP cron needs a path, a command cron a command and no path.
  Command crons have no path, so the public edge has nothing to refuse.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronControl
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.HAProxyConfigSync, as: Sync

  require Ash.Query

  defp upsert(project, attrs) do
    Cron.upsert(
      Map.merge(%{project_id: project.id, name: uniq("job-"), schedule: "* * * * *"}, attrs),
      authorize?: false
    )
  end

  defp run(action, params, actor) do
    CronControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  describe "Cron resource" do
    test "a command cron takes an argv list and no path" do
      p = project!()
      assert {:ok, c} = upsert(p, %{kind: :command, command: ["php", "artisan", "schedule:run"]})
      assert c.kind == :command
      assert c.command == ["php", "artisan", "schedule:run"]
      assert c.path == nil
    end

    test "a command cron without a command, or with a path, is refused" do
      p = project!()
      assert {:error, _} = upsert(p, %{kind: :command})
      assert {:error, _} = upsert(p, %{kind: :command, command: []})
      assert {:error, _} = upsert(p, %{kind: :command, command: ["true"], path: "/x"})
    end

    test "an HTTP cron still needs a path" do
      assert {:error, _} = upsert(project!(), %{kind: :http})
    end

    test "argv items: no control characters, no single quotes, at most 32 items of 1024 bytes" do
      p = project!()

      for argv <- [
            ["echo", "a\nb"],
            ["echo", "it's"],
            [""],
            List.duplicate("x", 33),
            [String.duplicate("a", 1025)]
          ] do
        assert {:error, _} = upsert(p, %{kind: :command, command: argv}),
               "accepted #{inspect(argv, limit: 3)}"
      end
    end
  end

  describe "set_cron with kind command" do
    setup do
      %{admin: Factory.create!(:admin), project: project!()}
    end

    test "declares a command cron, default timeout 300 s, and says it has no edge path", %{
      admin: a,
      project: p
    } do
      assert {:ok, msg} =
               run(
                 :set_cron,
                 %{
                   project: p.slug,
                   name: "scheduler",
                   schedule: "* * * * *",
                   kind: "command",
                   command: ["php", "artisan", "schedule:run"]
                 },
                 a
               )

      c =
        Cron
        |> Ash.Query.filter(project_id == ^p.id and name == "scheduler")
        |> Ash.read_one!(authorize?: false)

      assert c.kind == :command
      assert c.timeout_s == 300
      assert msg =~ "php artisan schedule:run"
      refute msg =~ "edge refuses"
    end

    test "a command cron without command is refused", %{admin: a, project: p} do
      assert {:error, _} =
               run(
                 :set_cron,
                 %{project: p.slug, name: "s", schedule: "* * * * *", kind: "command"},
                 a
               )
    end

    test "list_crons shows the command", %{admin: a, project: p} do
      {:ok, _} =
        upsert(p, %{
          name: "scheduler",
          kind: :command,
          command: ["php", "artisan", "schedule:run"]
        })

      assert {:ok, out} = run(:list_crons, %{project: p.slug}, a)
      assert out =~ "scheduler: command php artisan schedule:run"
    end
  end

  test "the edge deny plan ignores command crons (they have no path)" do
    p = project!(%{domain: "cmd.example.test"})
    {:ok, _} = upsert(p, %{name: "scheduler", kind: :command, command: ["true"]})

    assert {:ok, pairs, undeniable} = Sync.cron_deny_plan()
    refute Enum.any?(pairs, fn {_k, v} -> v =~ "/scheduler" end)
    refute "#{p.slug}/scheduler" in undeniable
  end
end

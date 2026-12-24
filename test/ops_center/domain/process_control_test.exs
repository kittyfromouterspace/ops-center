defmodule OpsCenter.Domain.ProcessControlTest do
  @moduledoc """
  B-46: the MCP surface for background processes. Admin only; every change
  writes a typed OperatorAction row; argv is a list and root is refused.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.BackgroundProcess
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.ProcessControl
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    %{admin: Factory.create!(:admin), user: Factory.create!(:user), project: project!()}
  end

  defp run(action, params, actor) do
    ProcessControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp audit(p), do: OperatorAction |> Ash.Query.filter(project_id == ^p.id) |> Ash.read!(authorize?: false)

  defp named(p, name) do
    p.id |> BackgroundProcess.for_project!(authorize?: false) |> Enum.find(&(&1.name == name))
  end

  test "set_process creates, then updates by name keeping unset fields; audited", %{
    admin: a,
    project: p
  } do
    assert {:ok, msg} =
             run(
               :set_process,
               %{
                 project: p.slug,
                 name: "horizon",
                 argv: ["php", "artisan", "horizon"],
                 stop_seconds: 90
               },
               a
             )

    assert msg =~ "horizon created"

    assert %{argv: ["php", "artisan", "horizon"], stop_seconds: 90, processes: 1, replicas: :all} =
             named(p, "horizon")

    assert {:ok, _} = run(:set_process, %{project: p.slug, name: "horizon", processes: 2}, a)

    assert %{argv: ["php", "artisan", "horizon"], stop_seconds: 90, processes: 2} =
             named(p, "horizon")

    assert [:process_set, :process_set] = p |> audit() |> Enum.map(& &1.action_type)
  end

  test "the queue-worker builder, with the stop_seconds warning", %{admin: a, project: p} do
    assert {:ok, msg} =
             run(
               :set_process,
               %{
                 project: p.slug,
                 name: "queue",
                 queue_worker: %{"queue" => "default", "timeout" => 60},
                 stop_seconds: 30
               },
               a
             )

    assert msg =~ "WARNING"

    assert %{argv: ["php", "artisan", "queue:work", "--queue=default", "--timeout=60"]} =
             named(p, "queue")
  end

  test "refusals: root, a missing command, both forms, a bad name", %{admin: a, project: p} do
    assert {:error, e} =
             run(:set_process, %{project: p.slug, name: "w", argv: ["x"], run_user: "root"}, a)

    assert Exception.message(e) =~ "root"
    assert {:error, _} = run(:set_process, %{project: p.slug, name: "w"}, a)

    assert {:error, _} =
             run(:set_process, %{project: p.slug, name: "w", argv: ["x"], queue_worker: %{}}, a)

    assert {:error, _} = run(:set_process, %{project: p.slug, name: "Bad Name", argv: ["x"]}, a)

    assert {:error, _} =
             run(
               :set_process,
               %{project: p.slug, name: "w", argv: ["x"], working_dir: "/opt/../etc"},
               a
             )

    assert named(p, "w") == nil
  end

  test "restart bumps the generation; pause, resume, delete; all audited", %{admin: a, project: p} do
    {:ok, _} = run(:set_process, %{project: p.slug, name: "w", argv: ["sleep", "1000"]}, a)
    {:ok, _} = run(:restart_process, %{project: p.slug, process: "w"}, a)
    assert named(p, "w").gen == 1
    {:ok, _} = run(:pause_process, %{project: p.slug, process: "w"}, a)
    assert named(p, "w").paused
    {:ok, _} = run(:resume_process, %{project: p.slug, process: "w"}, a)
    refute named(p, "w").paused
    {:ok, list} = run(:list_processes, %{project: p.slug}, a)
    assert list =~ "w: sleep 1000"
    {:ok, _} = run(:delete_process, %{project: p.slug, process: "w"}, a)
    assert named(p, "w") == nil

    assert p |> audit() |> Enum.map(& &1.action_type) |> Enum.sort() ==
             Enum.sort([
               :process_set,
               :process_restart,
               :process_pause,
               :process_resume,
               :process_delete
             ])
  end

  test "non-admins are refused, also for reading", %{user: u, project: p} do
    assert {:error, %Forbidden{}} =
             run(:set_process, %{project: p.slug, name: "w", argv: ["x"]}, u)

    assert {:error, %Forbidden{}} = run(:list_processes, %{project: p.slug}, u)
  end
end

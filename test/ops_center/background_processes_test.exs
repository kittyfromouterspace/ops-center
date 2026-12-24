defmodule OpsCenter.BackgroundProcessesTest do
  @moduledoc "B-46: spec building, replicas: one placement, the Laravel queue-worker builder."
  use ExUnit.Case, async: true

  alias OpsCenter.BackgroundProcesses
  alias OpsCenter.BackgroundProcesses.HostRPC
  alias OpsCenter.Domain.ProcessControl

  defp proc(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        name: "worker",
        argv: ["php", "artisan", "queue:work"],
        run_user: nil,
        working_dir: "/opt/app",
        processes: 2,
        replicas: :all,
        start_seconds: 1,
        stop_seconds: 30,
        stop_signal: :TERM,
        paused: false,
        assigned_server: nil,
        gen: 0
      },
      attrs
    )
  end

  describe "spec_for/3" do
    test "all-replica processes everywhere; one only on its server; paused nowhere" do
      procs = [
        proc(%{name: "a"}),
        proc(%{name: "b", replicas: :one, assigned_server: "host-2"}),
        proc(%{name: "c", paused: true})
      ]

      assert %{processes: [%{name: "a"}]} = BackgroundProcesses.spec_for(procs, "host-1", "cfg1")

      assert %{processes: [%{name: "a"}, %{name: "b"}]} =
               BackgroundProcesses.spec_for(procs, "host-2", "cfg1")
    end

    test "the hash changes with the declaration, the restart generation and the app config" do
      base = BackgroundProcesses.spec_for([proc(%{})], "h", "cfg1").hash
      assert base == BackgroundProcesses.spec_for([proc(%{})], "h", "cfg1").hash
      refute base == BackgroundProcesses.spec_for([proc(%{gen: 1})], "h", "cfg1").hash
      refute base == BackgroundProcesses.spec_for([proc(%{processes: 3})], "h", "cfg1").hash
      refute base == BackgroundProcesses.spec_for([proc(%{})], "h", "cfg2").hash
    end

    test "a config hash the host would refuse is dropped, not passed on" do
      assert %{config_hash: nil} = BackgroundProcesses.spec_for([], "h", "not ok;")
    end
  end

  describe "decide_one/4: at most one runner" do
    test "unplaced: the first serving server in target order" do
      assert {:assign, "b"} =
               BackgroundProcesses.decide_one(
                 proc(%{replicas: :one}),
                 ["c", "b"],
                 ["a", "b", "c"],
                 &flunk/1
               )
    end

    test "assigned and still serving: kept, the old host is never asked" do
      p = proc(%{replicas: :one, assigned_server: "c"})

      assert :keep =
               BackgroundProcesses.decide_one(p, ["b", "c"], ["a", "b", "c"], fn _ ->
                 flunk("asked")
               end)
    end

    test "assigned server left: moves only after it proves the process stopped" do
      p = proc(%{replicas: :one, assigned_server: "a"})

      assert {:assign, "b"} =
               BackgroundProcesses.decide_one(p, ["b"], ["a", "b"], fn "a" -> :stopped end)

      assert :keep = BackgroundProcesses.decide_one(p, ["b"], ["a", "b"], fn "a" -> :running end)

      assert :keep =
               BackgroundProcesses.decide_one(p, ["b"], ["a", "b"], fn "a" -> :unreachable end)
    end

    test "stopped and nowhere to go: unassigned" do
      p = proc(%{replicas: :one, assigned_server: "a"})
      assert {:assign, nil} = BackgroundProcesses.decide_one(p, [], ["a"], fn _ -> :stopped end)
    end
  end

  describe "queue_worker_argv/1" do
    test "Forge's fields become queue:work flags, as argv" do
      assert {:ok, argv} =
               BackgroundProcesses.queue_worker_argv(%{
                 "connection" => "redis",
                 "queue" => "high,default",
                 "timeout" => 60,
                 "tries" => 3,
                 "max_time" => 3600,
                 "force" => true,
                 "wrapper" => "vendor/bin/runtime-exec"
               })

      assert argv == [
               "vendor/bin/runtime-exec",
               "php",
               "artisan",
               "queue:work",
               "redis",
               "--queue=high,default",
               "--timeout=60",
               "--tries=3",
               "--max-time=3600",
               "--force"
             ]
    end

    test "refuses shell syntax, unknown fields and bad numbers" do
      assert {:error, _} =
               BackgroundProcesses.queue_worker_argv(%{"queue" => "default; rm -rf /"})

      assert {:error, _} = BackgroundProcesses.queue_worker_argv(%{"connection" => "$(id)"})
      assert {:error, msg} = BackgroundProcesses.queue_worker_argv(%{"bogus" => 1})
      assert msg =~ "bogus"
      assert {:error, _} = BackgroundProcesses.queue_worker_argv(%{"timeout" => -1})
      assert {:error, _} = BackgroundProcesses.queue_worker_argv(%{"wrapper" => "a b"})
    end

    test "warns when the job timeout is not below stop_seconds" do
      assert ProcessControl.timeout_warning(60, 30) =~ "WARNING"
      assert ProcessControl.timeout_warning(60, 60) =~ "WARNING"
      assert ProcessControl.timeout_warning(20, 30) == nil
      assert ProcessControl.timeout_warning(nil, 30) == nil
    end
  end

  describe "HostRPC.classify/2: an older host agent" do
    test "undef from the host becomes a named, visible error" do
      undef =
        {:badrpc, {:EXIT, {:undef, [{Fusebox.ControlPlane, :process_state, ["x", "y"], []}]}}}

      assert {:error, :host_lacks_process_support} = HostRPC.classify(undef, :process_state)

      assert {:error, {:badrpc, :nodedown}} =
               HostRPC.classify({:badrpc, :nodedown}, :process_state)

      assert {:ok, :ok} = HostRPC.classify(:ok, :apply_processes)
    end
  end
end

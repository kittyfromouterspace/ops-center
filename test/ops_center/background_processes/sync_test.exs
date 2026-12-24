defmodule OpsCenter.BackgroundProcesses.SyncTest do
  @moduledoc """
  B-46: the sync from declarations to guest supervisors, against a fake host
  agent (this test process's dictionary holds the guests' state).
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias OpsCenter.BackgroundProcesses.Sync
  alias OpsCenter.Domain.BackgroundProcess
  alias OpsCenter.Domain.BackgroundProcessState

  defmodule FakeHost do
    @moduledoc false
    # Per server: :lacks_support | :down | %{supervisor:, hash:, instances:}
    def put(server, state), do: Process.put({:fake, server}, state)
    defp get(server), do: Process.get({:fake, server}, :down)

    def state(server, _slug, _vm) do
      send(self(), {:state, server})

      case get(server) do
        :lacks_support -> {:error, :host_lacks_process_support}
        :unreachable -> {:error, {:badrpc, :nodedown}}
        :down -> {:ok, %{supervisor: :down, hash: nil, instances: []}}
        %{} = s -> {:ok, s}
      end
    end

    def apply(server, _slug, _vm, spec) do
      send(self(), {:apply, server, Enum.map(spec.processes, & &1.name)})

      case get(server) do
        :lacks_support ->
          {:error, :host_lacks_process_support}

        :unreachable ->
          {:error, {:badrpc, :nodedown}}

        _ ->
          # The guest now runs exactly the spec.
          instances =
            for p <- spec.processes,
                i <- 1..p.processes,
                do: %{
                  name: p.name,
                  instance: i,
                  running: true,
                  restarts: 0,
                  failed: 0,
                  last_exit: nil,
                  last_exit_at: nil,
                  flapping: false
                }

          put(server, %{supervisor: :up, hash: spec.hash, instances: instances})
          :ok
      end
    end

    def vm_name(server, _slug) do
      case get(server) do
        :no_vm -> {:error, :no_vm}
        :unreachable -> {:error, {:badrpc, :nodedown}}
        _ -> {:ok, "vm-#{server}"}
      end
    end
  end

  setup do
    Application.put_env(:ops_center, :background_process_host, FakeHost)
    on_exit(fn -> Application.delete_env(:ops_center, :background_process_host) end)

    s1 = server!()
    s2 = server!()
    project = project!(%{target_servers: [s1.name, s2.name]})
    %{project: project, s1: s1, s2: s2}
  end

  defp declare!(project, attrs) do
    BackgroundProcess.upsert!(
      Map.merge(
        %{
          project_id: project.id,
          name: "worker",
          argv: ["php", "artisan", "queue:work"],
          processes: 2
        },
        attrs
      ),
      authorize?: false
    )
  end

  defp states(project), do: BackgroundProcessState.for_project!(project.id, authorize?: false)
  defp reload(bp), do: Ash.get!(BackgroundProcess, bp.id, authorize?: false)

  test "a fresh VM gets its spec; a matching hash is not re-applied", %{project: p, s1: s1} do
    replica!(p, s1, "10.0.0.1")
    declare!(p, %{})

    Sync.run(DateTime.utc_now())
    assert_received {:apply, server, ["worker"]}
    assert server == s1.name

    assert [%{server_name: ^server, running: 2, desired: 2, supervisor: :up, degraded_since: nil}] =
             states(p)

    Sync.run(DateTime.utc_now())
    refute_received {:apply, _, _}
  end

  test "an older host agent: a visible state, no crash, nothing applied", %{project: p, s1: s1} do
    replica!(p, s1, "10.0.0.1")
    declare!(p, %{})
    FakeHost.put(s1.name, :lacks_support)

    assert :ok = Sync.run(DateTime.utc_now())
    refute_received {:apply, _, _}

    assert [
             %{
               supervisor: :unreachable,
               running: 0,
               desired: 2,
               error: err,
               degraded_since: %DateTime{}
             }
           ] = states(p)

    assert err =~ "host_lacks_process_support"
  end

  test "degraded_since holds while degraded and clears when healthy", %{project: p, s1: s1} do
    replica!(p, s1, "10.0.0.1")
    declare!(p, %{})
    FakeHost.put(s1.name, :unreachable)

    t0 = DateTime.utc_now()
    Sync.run(t0)
    [%{degraded_since: since}] = states(p)
    # (steps stay inside the replica's 90 s heartbeat freshness)
    Sync.run(DateTime.shift(t0, second: 30))
    assert [%{degraded_since: ^since}] = states(p)

    FakeHost.put(s1.name, :down)
    Sync.run(DateTime.shift(t0, minute: 1))
    assert [%{degraded_since: nil}] = states(p)
  end

  describe "replicas: one" do
    test "placed on one server only", %{project: p, s1: s1, s2: s2} do
      replica!(p, s1, "10.0.0.1")
      replica!(p, s2, "10.0.0.2")
      bp = declare!(p, %{replicas: :one, processes: 1})

      Sync.run(DateTime.utc_now())
      assert reload(bp).assigned_server == s1.name
      assert_received {:apply, n1, ["worker"]}
      assert_received {:apply, n2, []}
      assert MapSet.new([n1, n2]) == MapSet.new([s1.name, s2.name])
    end

    test "moves only after the old server stopped it, and stops before it starts", %{
      project: p,
      s1: s1,
      s2: s2
    } do
      r1 = replica!(p, s1, "10.0.0.1")
      replica!(p, s2, "10.0.0.2")
      bp = declare!(p, %{replicas: :one, processes: 1})
      Sync.run(DateTime.utc_now())
      assert reload(bp).assigned_server == s1.name
      flush()

      # s1 stops serving (stale heartbeat) while its guest still runs the worker.
      Ash.update!(r1, %{last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -10)},
        action: :update,
        authorize?: false
      )

      Sync.run(DateTime.utc_now())

      assert reload(bp).assigned_server == s2.name
      msgs = flush()
      stop_at = Enum.find_index(msgs, &(&1 == {:apply, s1.name, []}))
      start_at = Enum.find_index(msgs, &(&1 == {:apply, s2.name, ["worker"]}))
      assert stop_at && start_at && stop_at < start_at
    end

    test "an unreachable old server keeps the assignment: never two runners", %{
      project: p,
      s1: s1,
      s2: s2
    } do
      r1 = replica!(p, s1, "10.0.0.1")
      replica!(p, s2, "10.0.0.2")
      bp = declare!(p, %{replicas: :one, processes: 1})
      Sync.run(DateTime.utc_now())
      flush()

      Ash.update!(r1, %{last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -10)},
        action: :update,
        authorize?: false
      )

      FakeHost.put(s1.name, :unreachable)
      Sync.run(DateTime.utc_now())

      assert reload(bp).assigned_server == s1.name
      refute_received {:apply, _, ["worker"]}
    end

    test "the old server's VM is gone: moves", %{project: p, s1: s1, s2: s2} do
      r1 = replica!(p, s1, "10.0.0.1")
      replica!(p, s2, "10.0.0.2")
      bp = declare!(p, %{replicas: :one, processes: 1})
      Sync.run(DateTime.utc_now())

      Ash.update!(r1, %{last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -10)},
        action: :update,
        authorize?: false
      )

      FakeHost.put(s1.name, :no_vm)
      Sync.run(DateTime.utc_now())
      assert reload(bp).assigned_server == s2.name
    end
  end

  test "rows of deleted processes go away", %{project: p, s1: s1} do
    replica!(p, s1, "10.0.0.1")
    bp = declare!(p, %{})
    Sync.run(DateTime.utc_now())
    assert [_] = states(p)

    Ash.destroy!(bp, authorize?: false)
    declare!(p, %{name: "other"})
    Sync.run(DateTime.utc_now())
    assert [%{process_name: "other"}] = states(p)
  end

  defp flush(acc \\ []) do
    receive do
      m -> flush([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end

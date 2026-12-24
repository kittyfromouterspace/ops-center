defmodule OpsCenter.Jobs.CronCommandRunnerTest do
  @moduledoc """
  B-44: a command cron (kind B) runs a declared argv in one healthy replica
  through that server's host agent.

  Fail over only when the command provably did not start (host agent not
  connected, the host refused before running, an old host agent). Once it
  started, a lost connection, an RPC timeout, a command timeout or a VM stop
  is final: running a job twice is worse than one recorded failure. A run
  interrupted by a VM stop (a deploy) is recorded as `interrupted` and never
  run again. The command's output is never stored or logged.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import ExUnit.CaptureLog
  import OpsCenter.CronFixtures

  alias OpsCenter.Crons.Command
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Jobs.CronRunner

  require Ash.Query

  setup do
    on_exit(fn -> Application.delete_env(:ops_center, :cron_command_call) end)
    project = project!()
    %{project: project}
  end

  defp args(cron, slot \\ ~U[2026-12-24 10:00:00Z], trigger \\ "schedule"),
    do: %{"cron_id" => cron.id, "slot_at" => DateTime.to_iso8601(slot), "trigger" => trigger}

  defp runs(cron), do: CronRun |> Ash.Query.filter(cron_id == ^cron.id) |> Ash.read!(authorize?: false)

  defp command_cron!(project, attrs \\ %{}) do
    cron!(
      project,
      Map.merge(
        %{kind: :command, path: nil, command: ["php", "artisan", "schedule:run"], timeout_s: 120},
        attrs
      )
    )
  end

  # Each call reports {target ip, slug, spec, timeout} and answers from `answers`
  # (one per call, in order).
  defp host(answers) do
    me = self()
    {:ok, agent} = Agent.start_link(fn -> answers end)

    Application.put_env(:ops_center, :cron_command_call, fn target, slug, spec, timeout_ms ->
      send(me, {:call, target.ip, slug, spec, timeout_ms})
      Agent.get_and_update(agent, fn [a | rest] -> {a, rest} end)
    end)
  end

  defp ran(m), do: {:ran, Map.merge(%{exit_code: 0, timed_out: false, interrupted: false, duration_ms: 5}, m)}

  test "runs the argv in a replica and records success with the exit code", %{project: p} do
    replica!(p, server!(), "172.20.1.10")
    cron = command_cron!(p)
    host([ran(%{})])

    assert :ok = perform_job(CronRunner, args(cron))

    slug = p.slug

    assert_received {:call, "172.20.1.10", ^slug, %{argv: ["php", "artisan", "schedule:run"], timeout_s: 120}, t}

    assert t > 120_000
    [run] = runs(cron)
    assert run.status == :succeeded
    assert run.exit_code == 0
    assert run.replica == "172.20.1.10"
    assert run.http_status == nil
  end

  test "a non-zero exit is a failure, a killed-by-timeout run is a timeout", %{project: p} do
    replica!(p, server!(), "172.20.1.10")
    failing = command_cron!(p)
    slow = command_cron!(p)
    host([ran(%{exit_code: 3}), ran(%{exit_code: 137, timed_out: true})])

    assert :ok = perform_job(CronRunner, args(failing))
    assert :ok = perform_job(CronRunner, args(slow))

    assert [%{status: :failed, exit_code: 3, error: "exit 3"}] = runs(failing)
    assert [%{status: :timeout, exit_code: 137}] = runs(slow)
  end

  test "fails over when the command did not start on the first replica", %{project: p} do
    replica!(p, server!(), "172.20.1.10", %{last_heartbeat_at: DateTime.utc_now()})

    replica!(p, server!(), "172.20.2.10", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -30)
    })

    cron = command_cron!(p)
    host([{:not_started, :host_unreachable}, ran(%{})])

    assert :ok = perform_job(CronRunner, args(cron))

    assert_received {:call, "172.20.1.10", _, _, _}
    assert_received {:call, "172.20.2.10", _, _, _}
    assert [%{status: :succeeded, replica: "172.20.2.10"}] = runs(cron)
  end

  test "not started anywhere is a failure that says so", %{project: p} do
    replica!(p, server!(), "172.20.1.10")
    cron = command_cron!(p)
    host([{:not_started, :host_agent_too_old}])

    assert :ok = perform_job(CronRunner, args(cron))
    assert [%{status: :failed, error: error}] = runs(cron)
    assert error =~ "not started"
    assert error =~ "host_agent_too_old"
  end

  for {label, answer, status} <- [
        {"a lost result", {:lost, :host_connection_lost}, :failed},
        {"an RPC timeout", {:lost, :rpc_timeout}, :failed},
        {"a command timeout", {:ran, %{exit_code: 137, timed_out: true, interrupted: false, duration_ms: 1}}, :timeout}
      ] do
    test "#{label} after the start is final: no second replica", %{project: p} do
      replica!(p, server!(), "172.20.1.10", %{last_heartbeat_at: DateTime.utc_now()})

      replica!(p, server!(), "172.20.2.10", %{
        last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -30)
      })

      cron = command_cron!(p)
      host([unquote(Macro.escape(answer)), ran(%{})])

      assert :ok = perform_job(CronRunner, args(cron))

      assert_received {:call, "172.20.1.10", _, _, _}
      refute_received {:call, "172.20.2.10", _, _, _}
      assert [%{status: unquote(status)}] = runs(cron)
    end
  end

  test "a run stopped by a VM stop is interrupted, never a success, never run again", %{
    project: p
  } do
    replica!(p, server!(), "172.20.1.10")
    cron = command_cron!(p, %{retry: true})
    host([ran(%{exit_code: 143, interrupted: true}), ran(%{})])

    assert :ok = perform_job(CronRunner, args(cron), attempt: 1)
    assert [%{status: :interrupted, error: error}] = runs(cron)
    assert error =~ "interrupted"

    # Even an Oban retry of this slot (attempt 2) does not run it on the new VM.
    assert :ok = perform_job(CronRunner, args(cron), attempt: 2)
    assert_received {:call, _, _, _, _}
    refute_received {:call, _, _, _, _}
    assert [%{status: :interrupted}] = runs(cron)
  end

  test "the command's output never reaches the run row or the log", %{project: p} do
    replica!(p, server!(), "172.20.1.10")
    cron = command_cron!(p)

    host([
      {:ran,
       %{
         exit_code: 1,
         timed_out: false,
         interrupted: false,
         duration_ms: 1,
         stdout: "jane@example.test"
       }}
    ])

    log = capture_log(fn -> assert :ok = perform_job(CronRunner, args(cron)) end)

    [run] = runs(cron)
    refute run.error =~ "jane@example.test"
    refute log =~ "jane@example.test"
    assert log =~ "exit 1"
  end

  test "no fresh replica is no_replica, and nothing is called", %{project: p} do
    cron = command_cron!(p)
    host([])

    assert :ok = perform_job(CronRunner, args(cron))
    refute_received {:call, _, _, _, _}
    assert [%{status: :no_replica}] = runs(cron)
  end

  test "overlap: allow lets the next slot start while a long run ends (sub-minute schedulers)",
       %{project: p} do
    replica!(p, server!(), "172.20.1.10")
    cron = command_cron!(p, %{schedule: "* * * * *", overlap: :allow})

    {:ok, _} =
      CronRun.start(
        %{
          cron_id: cron.id,
          project_id: p.id,
          slot_at: ~U[2026-12-24 09:59:00Z],
          trigger: :schedule,
          status: :running,
          started_at: DateTime.utc_now(),
          attempts: 1
        },
        authorize?: false
      )

    host([ran(%{})])
    assert :ok = perform_job(CronRunner, args(cron, ~U[2026-12-24 10:00:00Z]))
    assert_received {:call, _, _, _, _}
  end

  describe "Command.interpret/1 (raw RPC results)" do
    test "maps the host agent's answers and the RPC failures" do
      m = %{exit_code: 0, timed_out: false, interrupted: false, duration_ms: 3}
      assert {:ran, ^m} = Command.interpret({:ok, m})

      assert {:not_started, :vm_not_found} =
               Command.interpret({:error, {:not_started, :vm_not_found}})

      assert {:lost, :closed} = Command.interpret({:error, {:lost, :closed}})
      assert {:lost, :rpc_timeout} = Command.interpret({:badrpc, :timeout})
      assert {:lost, :host_connection_lost} = Command.interpret({:badrpc, :nodedown})

      undef = {:badrpc, {:EXIT, {:undef, [{Fusebox.ControlPlane, :run_cron_command, [], []}]}}}
      assert {:not_started, :host_agent_too_old} = Command.interpret(undef)
    end

    test "never retries the RPC: one call, even on nodedown" do
      me = self()

      rpc = fn _node, _m, _f, _a, _t ->
        send(me, :rpc)
        {:badrpc, :nodedown}
      end

      assert {:lost, :host_connection_lost} =
               Command.call(
                 %{ip: "172.20.1.10", server_name: "srv"},
                 "example_app",
                 %{argv: ["true"], timeout_s: 5},
                 10_000,
                 node_for: fn "srv" -> :"fusebox@10.80.1.1" end,
                 connected?: fn _ -> true end,
                 rpc: rpc
               )

      assert_received :rpc
      refute_received :rpc
    end

    test "an unconnected host agent means not started, without an RPC" do
      rpc = fn _, _, _, _, _ -> flunk("no RPC to an unconnected host") end

      assert {:not_started, :host_unreachable} =
               Command.call(
                 %{ip: "172.20.1.10", server_name: "srv"},
                 "example_app",
                 %{argv: ["true"], timeout_s: 5},
                 10_000,
                 node_for: fn _ -> :"fusebox@10.80.1.1" end,
                 connected?: fn _ -> false end,
                 rpc: rpc
               )
    end
  end
end

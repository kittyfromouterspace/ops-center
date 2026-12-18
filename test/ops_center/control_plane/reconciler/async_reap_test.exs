defmodule OpsCenter.ControlPlane.Reconciler.AsyncReapTest do
  @moduledoc """
  B-445 §D10: `:swap_reap_old` is dispatched to Oban instead of blocking the
  reconciler tick.

  The stop of the OUTGOING VM blocks nothing traffic-side, yet it ran as a
  30s-timeout `:rpc.call` inside `invoke_actuator/2`'s advisory-lock
  transaction — 14 of 292 dispatches failed over 7 days, each holding a
  pooled connection while it did.

  Two properties carry the safety of this change and both are pinned here:

    * **only `:swap_reap_old` is async.** Four other actions route through the
      same Fusebox primitive, and every one of them needs its outcome in the
      same breath as its dispatch — `:swap_rollback` stops a known-bad VM,
      the two `recreate_*` actions ARE the remediation, and `:unplace`'s
      success deletes the `ReplicaState` row.
    * **it fails CLOSED.** The swap attempt ends `:converged` right after
      this call, so an enqueue that quietly did nothing would leak a VM with
      every signal reporting success — the exact class this codebase keeps
      paying for. A failed enqueue must reap inline instead.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  alias OpsCenter.ControlPlane.Reconciler.SwapBook
  alias OpsCenter.Jobs.SwapReapWorker

  @old String.duplicate("a", 64)
  @new String.duplicate("b", 64)

  defmodule RecordingActuator do
    @moduledoc false
    def swap_reap(_ctx, hash) do
      send(self(), {:reaped_inline, hash})
      :ok
    end
  end

  setup do
    on_exit(fn -> Application.delete_env(:ops_center, :async_swap_reap) end)
    :ok
  end

  defp ctx(opts \\ []) do
    %{
      project: %{id: Ecto.UUID.generate(), slug: "reap-proj"},
      server: %{id: Ecto.UUID.generate(), name: "reap-srv"},
      placement_name: Keyword.get(opts, :placement, "default"),
      swap_attempt: %{
        previous_version: Keyword.get(opts, :previous, @old),
        target_version: Keyword.get(opts, :target, @new)
      },
      decision: %{observed_version: @old, swap_target_version: @new, desired_version: @new}
    }
  end

  describe "async ON (default)" do
    test "enqueues the stop and does NOT block the tick on the RPC" do
      c = ctx()

      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :swap_reap_old, c)

      refute_received {:reaped_inline, _}, "the actuator RPC must not run on the reconciler tick"

      assert_enqueued(
        worker: SwapReapWorker,
        args: %{
          project_id: c.project.id,
          server_id: c.server.id,
          placement_name: "default",
          version: @old
        }
      )
    end

    test "the OLD version is enqueued, never the new one" do
      # The pre-B-104 ShadowRun bug passed the TARGET hash to swap_reap and
      # would have stopped the freshly-started VM. Moving the call to a job
      # must not resurrect that.
      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :swap_reap_old, ctx())

      assert [job] = all_enqueued(worker: SwapReapWorker)
      assert job.args["version"] == @old
      refute job.args["version"] == @new
    end

    test "co-located placements enqueue separately" do
      assert {:ok, nil} =
               SwapBook.invoke_one(RecordingActuator, :swap_reap_old, ctx(placement: "ingest"))

      assert [job] = all_enqueued(worker: SwapReapWorker)
      assert job.args["placement_name"] == "ingest"
    end

    test "the corrupted-bookkeeping guard still short-circuits — nothing is enqueued" do
      # previous == target means the swap lost the real old version (B-050
      # TOCTOU). Reaping on that would stop the NEW VM.
      assert {:ok, nil} =
               SwapBook.invoke_one(RecordingActuator, :swap_reap_old, ctx(previous: @new))

      assert [] = all_enqueued(worker: SwapReapWorker)
      refute_received {:reaped_inline, _}

      assert {:ok, nil} =
               SwapBook.invoke_one(RecordingActuator, :swap_reap_old, ctx(previous: nil))

      assert [] = all_enqueued(worker: SwapReapWorker)
    end
  end

  describe "the safety boundary: everything else stays inline" do
    test ":swap_rollback reaps inline even with async on" do
      # The failure path. It stops the NEW, unhealthy VM; deferring it would
      # leave a known-bad VM serving while the swap is declared over.
      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :swap_rollback, ctx())

      assert_received {:reaped_inline, @new}
      assert [] = all_enqueued(worker: SwapReapWorker)
    end

    test "the self-heal and unplace actions reap inline even with async on" do
      for action <- [:recreate_app_dead, :recreate_app_verdict, :unplace] do
        assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, action, ctx())

        assert_received {:reaped_inline, @old},
                        "#{action} must actuate synchronously — its outcome drives the next tick"
      end

      assert [] = all_enqueued(worker: SwapReapWorker)
    end
  end

  describe "async OFF" do
    test "restores the pre-B-445 inline dispatch exactly" do
      Application.put_env(:ops_center, :async_swap_reap, false)

      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :swap_reap_old, ctx())

      assert_received {:reaped_inline, @old}
      assert [] = all_enqueued(worker: SwapReapWorker)
    end
  end

  describe "fail-closed" do
    test "an enqueue that fails reaps INLINE rather than dropping the reap" do
      # A ctx the enqueue cannot build args from. The attempt is about to end
      # :converged, so returning {:ok, nil} here without either a job or a
      # stop would leak the VM behind a success signal.
      broken = %{
        project: %{slug: "reap-proj"},
        server: %{name: "reap-srv"},
        swap_attempt: %{previous_version: @old, target_version: @new}
      }

      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :swap_reap_old, broken)

      assert_received {:reaped_inline, @old},
                      "a failed enqueue MUST fall back to the inline reap"

      assert [] = all_enqueued(worker: SwapReapWorker)
    end

    test "enqueue/2 reports failure instead of raising into the control loop" do
      assert {:error, _} =
               SwapReapWorker.enqueue(%{project: %{slug: "x"}, server: %{name: "y"}}, @old)
    end
  end

  describe "worker" do
    test "a project that no longer exists is cancelled, not retried 10 times" do
      job = %Oban.Job{
        args: %{
          "project_id" => Ecto.UUID.generate(),
          "server_id" => Ecto.UUID.generate(),
          "placement_name" => "default",
          "version" => @old
        },
        attempt: 1,
        max_attempts: 10
      }

      assert {:cancel, _} = SwapReapWorker.perform(job)
    end
  end
end

defmodule OpsCenter.ControlPlane.Reconciler.DispatchTest do
  @moduledoc """
  B-1462 steps 1–2 contract tests for the shared dispatch boundary:
  the placement-scoped fence is real and no actuation happens while it is
  held. B-5299: the fence is a committed row lease, so no transaction or
  connection checkout spans the actuator RPC.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Reconciler.Dispatch
  alias OpsCenter.Factory
  alias OpsCenter.Repo

  defmodule CountingActuator do
    @moduledoc "Records invocation in the caller's mailbox (dispatch runs in-caller)."
    @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

    def apply_version(_ctx), do: :ok

    def apply_config(ctx) do
      send(self(), {:invoked, :apply_config})
      send(self(), {:invoked, :apply_config, in_transaction?: Repo.in_transaction?()})

      %{rows: rows} =
        Repo.query!(
          "SELECT holder, action, expires_at > $2 FROM actuation_leases WHERE lock_key = $1",
          [Dispatch.lock_key(ctx), DateTime.utc_now()]
        )

      send(self(), {:lease_during_rpc, rows})

      case Process.get(:actuator_mode, :ok) do
        :ok ->
          :ok

        :fail ->
          {:error, :boom}

        :raise ->
          raise "actuator blew up"

        {:steal, key} ->
          Repo.query!(
            "UPDATE actuation_leases SET holder = 'thief/1' WHERE lock_key = $1",
            [key]
          )

          :ok
      end
    end

    def swap_start_new(_ctx), do: :ok
    def swap_health_check_new(_ctx), do: :ok
    def swap_haproxy_converge(_ctx), do: :ok
    def swap_reap(_ctx, _hash), do: :ok
  end

  setup do
    prev = Application.get_env(:ops_center, :reconciler_actuator)
    Application.put_env(:ops_center, :reconciler_actuator, CountingActuator)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :reconciler_actuator),
        else: Application.put_env(:ops_center, :reconciler_actuator, prev)
    end)

    project = Factory.create!(:project, %{slug: "disp-#{System.unique_integer([:positive])}"})
    server = Factory.create!(:server, %{name: "disp-srv-#{System.unique_integer([:positive])}"})

    ctx = %{
      project: project,
      server: server,
      placement_name: nil,
      decision: %{desired_version: "deadbeefdeadbeef"}
    }

    %{ctx: ctx}
  end

  # B-5299: the fence is a committed row lease (`actuation_leases`), not a
  # transaction-scoped advisory lock held across the RPC. A second
  # control-plane replica contends by finding a live row with another holder.

  test "the fence key is placement-scoped: nil and \"default\" are the same seat", %{ctx: ctx} do
    assert Dispatch.lock_key(ctx) == "#{ctx.project.id}:#{ctx.server.id}:default"
    assert Dispatch.lock_key(%{ctx | placement_name: "default"}) == Dispatch.lock_key(ctx)
    assert Dispatch.lock_key(%{ctx | placement_name: "ingest"}) != Dispatch.lock_key(ctx)
  end

  test "a dispatch does not actuate while another holder has a live lease, then proceeds", %{
    ctx: ctx
  } do
    put_lease!(Dispatch.lock_key(ctx), "other-node/1", 300)

    assert {:not_attempted, :advisory_lock_held} =
             Dispatch.dispatch(:apply_config, ctx, via: "test")

    refute_received {:invoked, :apply_config}

    Repo.query!("DELETE FROM actuation_leases WHERE lock_key = $1", [Dispatch.lock_key(ctx)])

    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    assert_received {:invoked, :apply_config}
  end

  test "different placements on the same (project, server) do NOT contend", %{ctx: ctx} do
    ingest_ctx = %{ctx | placement_name: "ingest"}
    put_lease!(Dispatch.lock_key(ctx), "other-node/1", 300)

    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ingest_ctx, via: "test")
    assert_received {:invoked, :apply_config}
  end

  test "the actuator runs with no transaction open (no DB checkout spans the RPC)", %{ctx: ctx} do
    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    assert_received {:invoked, :apply_config, in_transaction?: false}
  end

  test "while the actuator runs, its lease is a committed row naming the action", %{ctx: ctx} do
    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    assert_received {:lease_during_rpc, [[_holder, "apply_config", true]]}
  end

  test "an expired lease of another holder is taken over", %{ctx: ctx} do
    put_lease!(Dispatch.lock_key(ctx), "dead-node/1", -10)

    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    assert_received {:invoked, :apply_config}
  end

  test "the lease is released after success, failure and a raise", %{ctx: ctx} do
    for {mode, expect} <- [ok: {:ok, :ok, nil}, fail: {:ok, :failed, ":boom"}, raise: nil] do
      Process.put(:actuator_mode, mode)
      result = Dispatch.dispatch(:apply_config, ctx, via: "test")

      if expect,
        do: assert(result == expect),
        else: assert({:ok, :failed, "raised: " <> _} = result)

      assert lease_rows(Dispatch.lock_key(ctx)) == [],
             "the #{mode} path left its lease behind"
    end
  end

  test "a release never deletes a lease another holder took over meanwhile", %{ctx: ctx} do
    key = Dispatch.lock_key(ctx)
    Process.put(:actuator_mode, {:steal, key})

    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    assert [["thief/1"]] = lease_rows(key)
  end

  test "a lease error is a recorded failure, not a silent one", %{ctx: ctx} do
    Application.put_env(:ops_center, :dispatch_lease_query, fn _sql, _params ->
      {:error, :db_down}
    end)

    on_exit(fn -> Application.delete_env(:ops_center, :dispatch_lease_query) end)

    assert {:failed, "lease: " <> _} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    refute_received {:invoked, :apply_config}
  end

  defp put_lease!(key, holder, ttl_s) do
    now = DateTime.utc_now()

    Repo.query!(
      "INSERT INTO actuation_leases (lock_key, holder, action, acquired_at, expires_at) VALUES ($1, $2, 'apply_config', $3, $4)",
      [key, holder, now, DateTime.shift(now, second: ttl_s)]
    )
  end

  defp lease_rows(key) do
    Repo.query!("SELECT holder FROM actuation_leases WHERE lock_key = $1", [key]).rows
  end

  describe "B-2023: placement-aware apply stamp + in-flight dedupe" do
    alias OpsCenter.Domain.ReplicaState

    require Ash.Query

    defp replica!(ctx, placement, attrs) do
      {:ok, row} =
        ReplicaState
        |> Ash.Changeset.for_create(:record_heartbeat, %{
          project_id: ctx.project.id,
          server_id: ctx.server.id,
          placement_name: placement,
          health: :ok,
          app_last_heartbeat_at: Map.get(attrs, :app_last_heartbeat_at)
        })
        |> Ash.create(authorize?: false)

      case Map.get(attrs, :last_apply_attempted_at) do
        nil ->
          row

        at ->
          row
          |> Ash.Changeset.for_update(:update, %{last_apply_attempted_at: at})
          |> Ash.update!(authorize?: false)
      end
    end

    defp stamp_of(ctx, placement) do
      ReplicaState
      |> Ash.Query.filter(
        project_id == ^ctx.project.id and server_id == ^ctx.server.id and
          placement_name == ^placement
      )
      |> Ash.read_one!(authorize?: false)
      |> Map.get(:last_apply_attempted_at)
    end

    test "with two co-located placements the stamp lands on the named one only", %{ctx: ctx} do
      # Arrange: example_app's shape on server4 — web `default` + `ingest`
      replica!(ctx, "default", %{})
      replica!(ctx, "ingest", %{})

      # Act
      assert {:ok, _} =
               ReplicaState.mark_apply_attempted(ctx.project.id, ctx.server.id, "ingest", authorize?: false)

      # Assert
      assert %DateTime{} = stamp_of(ctx, "ingest")
      assert is_nil(stamp_of(ctx, "default"))
    end

    test "an apply_config whose placement is still booting from a fresh apply is skipped", %{
      ctx: ctx
    } do
      # Arrange: applied 5 s ago; the app's last heartbeat predates the apply
      now = DateTime.utc_now()

      replica!(ctx, "default", %{
        app_last_heartbeat_at: DateTime.shift(now, minute: -1),
        last_apply_attempted_at: DateTime.shift(now, second: -5)
      })

      # Act
      result = Dispatch.dispatch(:apply_config, ctx, via: "test")

      # Assert
      assert result == {:not_attempted, :apply_in_flight}
      refute_received {:invoked, :apply_config}
    end

    test "B-8: a scheduled retry after a failed migrate goes through despite the stamp", %{
      ctx: ctx
    } do
      now = DateTime.utc_now()

      replica!(ctx, "default", %{
        app_last_heartbeat_at: DateTime.shift(now, minute: -1),
        last_apply_attempted_at: DateTime.shift(now, second: -20)
      })

      ctx = put_in(ctx, [:decision], Map.put(ctx.decision, :metadata, %{apply_retry: 2}))

      assert {:ok, :ok, _} = Dispatch.dispatch(:apply_config, ctx, via: "test")
      assert_received {:invoked, :apply_config}
    end

    test "once the app has heartbeated after the apply, a new apply_config goes through", %{
      ctx: ctx
    } do
      now = DateTime.utc_now()

      replica!(ctx, "default", %{
        app_last_heartbeat_at: now,
        last_apply_attempted_at: DateTime.shift(now, minute: -2)
      })

      assert {:ok, :ok, _} = Dispatch.dispatch(:apply_config, ctx, via: "test")
      assert_received {:invoked, :apply_config}
    end
  end
end

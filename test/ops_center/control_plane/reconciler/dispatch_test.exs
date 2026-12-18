defmodule OpsCenter.ControlPlane.Reconciler.DispatchTest do
  @moduledoc """
  B-1462 steps 1–2 contract tests for the shared dispatch boundary:
  the placement-scoped fence is real, contended from a FOREIGN
  connection (the way a second control-plane replica would contend),
  and no actuation happens while the fence is held.
  """

  use OpsCenter.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias OpsCenter.ControlPlane.Reconciler.Dispatch
  alias OpsCenter.Factory

  defmodule CountingActuator do
    @moduledoc "Records invocation in the caller's mailbox (dispatch runs in-caller)."
    @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

    def apply_version(_ctx), do: :ok

    def apply_config(_ctx) do
      send(self(), {:invoked, :apply_config})
      :ok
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

  test "the fence key is placement-scoped: nil and \"default\" are the same seat", %{ctx: ctx} do
    assert Dispatch.lock_key(ctx) == "#{ctx.project.id}:#{ctx.server.id}:default"
    assert Dispatch.lock_key(%{ctx | placement_name: "default"}) == Dispatch.lock_key(ctx)
    assert Dispatch.lock_key(%{ctx | placement_name: "ingest"}) != Dispatch.lock_key(ctx)
  end

  test "a dispatch does not actuate while a FOREIGN connection holds the fence, then proceeds", %{
    ctx: ctx
  } do
    holder = start_holder_conn!(Dispatch.lock_key(ctx))

    # Fence held server-side → the dispatch must not reach the actuator.
    assert {:not_attempted, :advisory_lock_held} =
             Dispatch.dispatch(:apply_config, ctx, via: "test")

    refute_received {:invoked, :apply_config}

    # Fence released → same dispatch proceeds.
    release_holder_conn!(holder)

    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ctx, via: "test")
    assert_received {:invoked, :apply_config}
  end

  test "different placements on the same (project, server) do NOT contend", %{ctx: ctx} do
    ingest_ctx = %{ctx | placement_name: "ingest"}
    holder = start_holder_conn!(Dispatch.lock_key(ctx))

    # The default seat is held; the ingest seat is free and dispatches.
    assert {:ok, :ok, nil} = Dispatch.dispatch(:apply_config, ingest_ctx, via: "test")
    assert_received {:invoked, :apply_config}

    release_holder_conn!(holder)
  end

  # --- foreign-connection fence holder -------------------------------------
  #
  # A RAW Postgrex connection, outside the sandbox pool: the advisory lock
  # is server-side state, so a second connection is exactly how a second
  # control-plane replica (or the reactive Loop vs the fallback worker on
  # the same node) contends.

  defp start_holder_conn!(lock_key) do
    cfg = Application.get_env(:ops_center, OpsCenter.Repo)

    {:ok, conn} =
      Postgrex.start_link(
        hostname: Keyword.fetch!(cfg, :hostname),
        port: Keyword.get(cfg, :port, 5432),
        database: Keyword.fetch!(cfg, :database),
        username: Keyword.fetch!(cfg, :username),
        password: Keyword.get(cfg, :password)
      )

    Postgrex.query!(conn, "BEGIN", [])

    assert %{rows: [[true]]} =
             Postgrex.query!(conn, "SELECT pg_try_advisory_xact_lock(hashtext($1::text))", [
               lock_key
             ]),
           "test setup failed to take the fence — is another holder leaking?"

    conn
  end

  defp release_holder_conn!(conn) do
    Postgrex.query!(conn, "COMMIT", [])
    GenServer.stop(conn)
    :ok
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

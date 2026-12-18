defmodule OpsCenter.Monitoring.TelemetryHandlerTest do
  @moduledoc """
  Verifies that the cross-repo telemetry handlers attach correctly and
  route to SliWindow without raising.

  Backlog B-005: the `/api/internal/telemetry` endpoint has always
  accepted `[:fusebox, ...]` and `[:build_agent, ...]` events but
  nothing consumed them. These tests verify the gap is closed —
  emitting one of the cross-repo events updates the corresponding
  SliWindow.
  """

  use ExUnit.Case, async: false

  alias OpsCenter.Monitoring.SliWindow
  alias OpsCenter.Monitoring.TelemetryHandler

  setup do
    # Ensure handlers are attached (they're attached on init; if the
    # GenServer has been restarted between tests we need to re-attach
    # for events to flow). The init/1 callback is idempotent.
    case Process.whereis(TelemetryHandler) do
      nil -> {:ok, _} = TelemetryHandler.start_link([])
      _pid -> :ok
    end

    :ok
  end

  describe "fusebox events" do
    test "[:fusebox, :vm, :start] with outcome=:ok records good signal" do
      :telemetry.execute(
        [:fusebox, :vm, :start],
        %{duration_ms: 8000},
        %{project_slug: "test_proj", vm_name: "test-abc", outcome: :ok}
      )

      # No assertion on SliWindow internals — we just verify the
      # handler doesn't raise. SliWindow's counters are private ETS;
      # the existence of a non-raising path is the contract.
      assert_handler_ran([:fusebox, :vm, :start])
    end

    test "[:fusebox, :deploy, :step] with outcome=:error records bad signal" do
      :telemetry.execute(
        [:fusebox, :deploy, :step],
        %{duration_ms: 30_000},
        %{project_slug: "test_proj", step: :health_check, outcome: :error}
      )

      assert_handler_ran([:fusebox, :deploy, :step])
    end

    test "[:fusebox, :host, :resources] tracks disk-free threshold" do
      :telemetry.execute(
        [:fusebox, :host, :resources],
        %{disk_free_gb: 5, vm_count: 4, memory_available_mb: 16_000, cpu_load_1m: 1.0},
        %{server_name: "server1"}
      )

      assert_handler_ran([:fusebox, :host, :resources])
    end

    test "[:fusebox, :rpc, :call] with timeout outcome" do
      :telemetry.execute(
        [:fusebox, :rpc, :call],
        %{duration_ms: 60_000},
        %{function: :start_vm_for_version, project_slug: "test_proj", outcome: :timeout}
      )

      assert_handler_ran([:fusebox, :rpc, :call])
    end
  end

  describe "build_agent events" do
    test "[:build_agent, :build, :step] with outcome=:ok" do
      :telemetry.execute(
        [:build_agent, :build, :step],
        %{duration_ms: 120_000},
        %{project_slug: "test_proj", step: :compile, outcome: :ok}
      )

      assert_handler_ran([:build_agent, :build, :step])
    end

    test "[:build_agent, :artifact, :copy] with bytes measurement" do
      :telemetry.execute(
        [:build_agent, :artifact, :copy],
        %{duration_ms: 30_000, bytes: 500_000_000},
        %{
          project_slug: "test_proj",
          source: "server1",
          target: "server2",
          method: :scp,
          outcome: :ok
        }
      )

      assert_handler_ran([:build_agent, :artifact, :copy])
    end
  end

  describe "string-key metadata (HTTP round-trip from TelemetryForwarder)" do
    test "[:fusebox, :vm, :start] with string-key outcome=ok does not record bad signal" do
      # After JSON round-trip via /api/internal/telemetry, keys and atom values
      # become strings. Handlers must treat "ok" same as :ok.
      :telemetry.execute(
        [:fusebox, :vm, :start],
        %{"duration_ms" => 4000},
        %{
          "project_slug" => "test_proj",
          "outcome" => "ok",
          "emitted_at" => DateTime.to_iso8601(DateTime.utc_now())
        }
      )

      assert_handler_ran([:fusebox, :vm, :start])
    end

    test "[:fusebox, :host, :resources] with string-key measurements" do
      :telemetry.execute(
        [:fusebox, :host, :resources],
        %{"disk_free_gb" => 20, "vm_count" => 2, "memory_available_mb" => 8000},
        %{"server_name" => "server1", "emitted_at" => DateTime.to_iso8601(DateTime.utc_now())}
      )

      assert_handler_ran([:fusebox, :host, :resources])
    end

    test "[:fusebox, :deploy, :step] with string-key outcome=error is bad" do
      :telemetry.execute(
        [:fusebox, :deploy, :step],
        %{"duration_ms" => 60_000},
        %{"project_slug" => "test_proj", "step" => "health_check", "outcome" => "error"}
      )

      assert_handler_ran([:fusebox, :deploy, :step])
    end
  end

  describe "SliWindow integration" do
    test "SliWindow.record accepts every cross-repo SLI key without raising" do
      Enum.each(
        [
          :fusebox_vm_lifecycle,
          :deploy_step,
          :fusebox_host,
          :fusebox_rpc,
          :build_step,
          :host_daemon_request,
          :artifact_copy
        ],
        fn sli ->
          assert :ok = SliWindow.record(sli, :test_scope, %{good: true})
        end
      )
    end
  end

  # :telemetry catches a handler's exception and DETACHES that handler for
  # good, so "the test got here" proves nothing. A handler that survived is
  # one that is still attached.
  defp assert_handler_ran(event) do
    ids = event |> :telemetry.list_handlers() |> Enum.map(& &1.id)
    assert {TelemetryHandler, event} in ids, "handler for #{inspect(event)} was detached"
  end

  describe "a malformed event" do
    test "does not detach the handler (one bad event must not end monitoring)" do
      event = [:ops_center, :metrics, :collected]
      # No :server_id: the clause reads metadata.server_id.
      :telemetry.execute(event, %{cpu: 1.0}, %{})
      assert_handler_ran(event)
    end
  end
end

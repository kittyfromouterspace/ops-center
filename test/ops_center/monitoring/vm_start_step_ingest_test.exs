defmodule OpsCenter.Monitoring.VmStartStepIngestTest do
  @moduledoc """
  B-445 §A: the fusebox -> ops_center wire contract for start-step timings.

  These tests drive `:telemetry.execute/3` exactly as
  `InternalController.emit_single_telemetry_event/1` does after a JSON
  round-trip — i.e. with **string** keys and **string** values — because that
  is the only path these events take in production. A test that emits atoms
  would pass while prod silently dropped every row.

  The specific traps guarded here, both found by reading
  `Fusebox.TelemetryForwarder.serialize_value/1`:

    * every atom is stringified, `nil` included, so an absent `reason` arrives
      as the four-character string `"nil"`;
    * the pre-B-445 whole-call event carries `slug`, not `project_slug`.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.VmStartStep

  require Ash.Query

  defp emit(event, measurements, metadata) do
    :telemetry.execute(event, measurements, metadata)
    # The handler writes synchronously inside the emitting process.
    :ok
  end

  defp steps do
    VmStartStep
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read!(authorize?: false)
  end

  # The exact shape a forwarded event has after JSON: string keys, string
  # values, `nil` rendered as "nil".
  defp wire_metadata(overrides) do
    Map.merge(
      %{
        "project_slug" => "example_app",
        "server_name" => "server4",
        "vm_name" => "example-app-03d170b87ca3",
        "placement_name" => "default",
        "hash" => "03d170b87ca325f3b97b33364fddbb0b6fccba8a37109a06edd0656f46c40401",
        "step" => "start_app",
        "outcome" => "ok",
        "reason" => "nil",
        "emitted_at" => DateTime.to_iso8601(DateTime.utc_now())
      },
      overrides
    )
  end

  describe "start_step ingest over the HTTP wire shape" do
    test "persists a row with the step, duration and identity" do
      emit([:fusebox, :vm, :start_step], %{"duration_ms" => 138_412}, wire_metadata(%{}))

      assert [step] = steps()
      assert step.project_slug == "example_app"
      assert step.server_name == "server4"
      assert step.vm_name == "example-app-03d170b87ca3"
      assert step.step == :start_app
      assert step.duration_ms == 138_412
      assert step.outcome == :ok
    end

    test "a stringified nil reason is stored as NULL, not the string \"nil\"" do
      emit([:fusebox, :vm, :start_step], %{"duration_ms" => 10}, wire_metadata(%{}))

      assert [step] = steps()
      assert is_nil(step.reason), "reason was #{inspect(step.reason)} — 'nil' leaked as a string"
    end

    test "a failing step is recorded with its duration and reason" do
      emit(
        [:fusebox, :vm, :start_step],
        %{"duration_ms" => 90_000},
        wire_metadata(%{"step" => "inject_image", "outcome" => "error", "reason" => ":enospc"})
      )

      assert [step] = steps()
      assert step.step == :inject_image
      assert step.outcome == :error
      assert step.reason == ":enospc"
      # The point of recording failures: a failed step still burned 90s.
      assert step.duration_ms == 90_000
    end

    test "every step name fusebox emits is accepted" do
      for name <- ~w(ensure_artifact stop_others write_env inject_image start_vm start_app) do
        emit(
          [:fusebox, :vm, :start_step],
          %{"duration_ms" => 1},
          wire_metadata(%{"step" => name})
        )
      end

      assert length(steps()) == 6
      assert steps() |> Enum.map(& &1.step) |> Enum.uniq() |> length() == 6
    end

    test "every §C9 start_app phase name is accepted" do
      # These arrive on [:fusebox, :vm, :start_app_step] rather than
      # :start_step, so both events must reach the same recorder.
      for name <- ~w(app_stop_sweep app_migrate app_migrate_settle app_daemon_spawn
                     app_beam_appear app_stability) do
        emit(
          [:fusebox, :vm, :start_app_step],
          %{"duration_ms" => 1},
          wire_metadata(%{"step" => name})
        )
      end

      assert length(steps()) == 6
      assert steps() |> Enum.map(& &1.step) |> Enum.uniq() |> length() == 6
    end

    test "every §C9 inc2 host-side round-trip name is accepted" do
      # inc1's sum-of-parts check failed in prod: the in-script phases summed to
      # ~37-44s in BOTH the 39s and 122s bands while start_app ranged 40->144s,
      # so the variance was outside the shell entirely. These are that region.
      for name <- ~w(app_push_env app_push_token app_push_endpoint app_ssh_exec app_ship_log) do
        emit(
          [:fusebox, :vm, :start_app_step],
          %{"duration_ms" => 1},
          wire_metadata(%{"step" => name})
        )
      end

      assert length(steps()) == 5
      assert steps() |> Enum.map(& &1.step) |> Enum.uniq() |> length() == 5
    end

    test "the §C9 phases sum to the start_app total they decompose" do
      # The property that makes the decomposition trustworthy: if these stop
      # summing to start_app, time is being spent somewhere still unnamed.
      phases = [
        {"app_stop_sweep", 12_000},
        {"app_migrate", 40_000},
        {"app_migrate_settle", 9_000},
        {"app_daemon_spawn", 1_000},
        {"app_beam_appear", 45_000},
        {"app_stability", 8_000}
      ]

      for {name, ms} <- phases do
        emit(
          [:fusebox, :vm, :start_app_step],
          %{"duration_ms" => ms},
          wire_metadata(%{"step" => name})
        )
      end

      emit(
        [:fusebox, :vm, :start_step],
        %{"duration_ms" => 115_000},
        wire_metadata(%{"step" => "start_app"})
      )

      rows = steps()

      parts =
        rows |> Enum.reject(&(&1.step == :start_app)) |> Enum.map(& &1.duration_ms) |> Enum.sum()

      [total] = rows |> Enum.filter(&(&1.step == :start_app)) |> Enum.map(& &1.duration_ms)

      assert parts == 115_000
      assert total == parts
    end

    test "an unknown step name is dropped, not raised" do
      emit(
        [:fusebox, :vm, :start_step],
        %{"duration_ms" => 1},
        wire_metadata(%{"step" => "some_future_step"})
      )

      assert steps() == []
    end

    test "a missing slug is dropped rather than persisted as an orphan" do
      metadata = %{} |> wire_metadata() |> Map.delete("project_slug")
      emit([:fusebox, :vm, :start_step], %{"duration_ms" => 1}, metadata)

      assert steps() == []
    end
  end

  describe "whole-call event becomes the :total span" do
    test "the post-B-445 event with project_slug is persisted" do
      emit(
        [:fusebox, :vm, :start],
        %{"duration_ms" => 152_000},
        %{} |> wire_metadata() |> Map.delete("step")
      )

      assert [step] = steps()
      assert step.step == :total
      assert step.duration_ms == 152_000
    end

    test "a pre-B-445 fusebox emitting `slug` is still recorded" do
      # A fusebox that has not yet been upgraded — or a batch it buffered
      # before the upgrade — must not silently vanish during the rollout.
      metadata =
        %{}
        |> wire_metadata()
        |> Map.delete("project_slug")
        |> Map.delete("step")
        |> Map.put("slug", "example_app")

      emit([:fusebox, :vm, :start], %{"duration_ms" => 99_000}, metadata)

      assert [step] = steps()
      assert step.step == :total
      assert step.project_slug == "example_app"
    end
  end

  describe "instrumentation cannot break its caller" do
    test "a malformed event does not raise out of :telemetry.execute" do
      # The handler runs inside the ingest controller's process; a raise here
      # would fail an unrelated request.
      assert :ok =
               emit(
                 [:fusebox, :vm, :start_step],
                 %{"duration_ms" => "not-a-number"},
                 wire_metadata(%{})
               )

      # Nothing persisted (the cast fails the changeset), but no crash.
      assert steps() == []
    end
  end
end

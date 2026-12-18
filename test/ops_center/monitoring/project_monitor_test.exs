defmodule OpsCenter.Monitoring.ProjectMonitorTest do
  @moduledoc """
  B-635 regression: the DynamicSupervisor child spec `start_child/2` builds must
  target an EXISTING `start_link`. The bug was a `{__MODULE__, {id, slug}}` spec
  (which invokes `start_link/1` with the tuple) against a `start_link/2`
  definition → `:undef` → every per-project monitor silently failed to start on
  every VM boot. This asserts the spec's MFA arity matches an exported function,
  reproducing the exact failing path without booting the Registry/PubSub stack.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.ProjectMonitor

  test "the per-project child spec targets an exported start_link (arity match)" do
    # Same shape start_child/2 constructs.
    spec =
      Supervisor.child_spec(
        {ProjectMonitor, {Ecto.UUID.generate(), "demo_project"}},
        id: {:project_monitor, "demo"}
      )

    {mod, fun, args} = spec.start
    assert mod == ProjectMonitor
    assert fun == :start_link
    # Pre-fix: args is length 1 but only start_link/2 existed → false → :undef at boot.
    assert function_exported?(mod, fun, length(args)),
           "#{inspect(mod)}.#{fun}/#{length(args)} is not exported — the child spec would :undef at boot (B-635)"
  end
end

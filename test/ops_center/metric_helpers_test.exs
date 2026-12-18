defmodule OpsCenter.Domain.MetricHelpersTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.MetricHelpers

  # Build lightweight structs that mimic the shape MetricHelpers expects.
  # Only the fields accessed by the helper functions are required.
  defp metric(attrs) do
    defaults = %{
      id: Ash.UUID.generate(),
      server_id: Ash.UUID.generate(),
      metric_type: :cpu,
      value: 0.0,
      recorded_at: DateTime.utc_now()
    }

    struct = Map.merge(defaults, Map.new(attrs))
    struct
  end

  defp server(attrs) do
    defaults = %{id: Ash.UUID.generate(), name: "test-server"}
    Map.merge(defaults, Map.new(attrs))
  end

  defp vm(attrs) do
    defaults = %{id: Ash.UUID.generate(), server_id: Ash.UUID.generate()}
    Map.merge(defaults, Map.new(attrs))
  end

  describe "enrich_servers/3" do
    test "enriches servers with zero values when no metrics or VMs" do
      srv = server(%{})
      [enriched] = MetricHelpers.enrich_servers([srv], [], [])

      assert enriched.cpu_percent == 0.0
      assert enriched.memory_percent == 0.0
      assert enriched.disk_percent == 0.0
      assert enriched.vms_count == 0
    end

    test "enriches servers with matching metric values" do
      sid = Ash.UUID.generate()
      srv = server(%{id: sid})

      now = DateTime.utc_now()
      earlier = DateTime.shift(now, minute: -1)

      metrics = [
        metric(%{server_id: sid, metric_type: :cpu, value: 75.5, recorded_at: now}),
        metric(%{server_id: sid, metric_type: :cpu, value: 50.0, recorded_at: earlier}),
        metric(%{server_id: sid, metric_type: :memory, value: 60.0, recorded_at: now}),
        metric(%{server_id: sid, metric_type: :disk, value: 40.0, recorded_at: now})
      ]

      [enriched] = MetricHelpers.enrich_servers([srv], metrics, [])

      # Should pick the most recent CPU metric (75.5, not 50.0)
      assert enriched.cpu_percent == 75.5
      assert enriched.memory_percent == 60.0
      assert enriched.disk_percent == 40.0
      assert enriched.vms_count == 0
    end

    test "counts VMs per server" do
      sid = Ash.UUID.generate()
      srv = server(%{id: sid})

      vms = [
        vm(%{server_id: sid}),
        vm(%{server_id: sid}),
        vm(%{server_id: Ash.UUID.generate()})
      ]

      [enriched] = MetricHelpers.enrich_servers([srv], [], vms)

      assert enriched.vms_count == 2
    end

    test "handles multiple servers independently" do
      sid1 = Ash.UUID.generate()
      sid2 = Ash.UUID.generate()
      srv1 = server(%{id: sid1, name: "server-1"})
      srv2 = server(%{id: sid2, name: "server-2"})

      now = DateTime.utc_now()

      metrics = [
        metric(%{server_id: sid1, metric_type: :cpu, value: 90.0, recorded_at: now}),
        metric(%{server_id: sid2, metric_type: :cpu, value: 10.0, recorded_at: now})
      ]

      vms = [
        vm(%{server_id: sid1}),
        vm(%{server_id: sid1}),
        vm(%{server_id: sid2})
      ]

      [e1, e2] = MetricHelpers.enrich_servers([srv1, srv2], metrics, vms)

      assert e1.cpu_percent == 90.0
      assert e1.vms_count == 2
      assert e2.cpu_percent == 10.0
      assert e2.vms_count == 1
    end

    test "defaults VMs to empty list when not provided" do
      srv = server(%{})

      [enriched] = MetricHelpers.enrich_servers([srv], [])

      assert enriched.vms_count == 0
    end
  end
end

defmodule OpsCenter.ControlPlane.Convergers.ManagedUnitTransientTest do
  @moduledoc """
  B-1043 — the converger must distinguish "broken" from "busy".

  Between 2026-08-08 and 2026-08-10 this converger issued 13 spurious
  `systemctl restart meilisearch` on the two SERVING Meili nodes and converged
  nothing else, because `state != "active"` is true of a unit its owner is
  legitimately restarting. fusebox's meili ZFS transport stops and starts
  meilisearch on each serving host roughly every 30 minutes.

  These tests are written against the real production sequence, not an invented
  one — see the table in the moduledoc of the converger.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.ManagedUnit

  defp fact(server, units, opts \\ []) do
    %{
      server_name: server,
      collected_at: Keyword.get(opts, :collected_at, DateTime.utc_now()),
      services: %{"units" => units}
    }
  end

  defp svc(name) do
    %{name: name, kind: :host_unit, enabled: true, hosts: [], criticality: :high, recovery: nil}
  end

  @allowed %{"server4" => ~w(haproxy pgbouncer victorialogs meilisearch)}

  defp diagnose(units), do: ManagedUnit.diagnose_from([fact("server4", units)], [svc("meilisearch.service")], @allowed)

  describe "transitional states are not divergences" do
    for state <- ~w(activating deactivating reloading) do
      test "#{state} is the owner working on the unit, not the unit being down" do
        assert [] == diagnose(%{"meilisearch.service" => unquote(state)})
      end
    end

    test "the exact 2026-08-10 04:06 adoption window produces no divergence" do
      # fusebox: stop → zfs destroy → zfs clone → start. The pump caught it here.
      assert [] == diagnose(%{"meilisearch.service" => "deactivating"})
      assert [] == diagnose(%{"meilisearch.service" => "activating"})
    end
  end

  describe "settled non-active states are still divergences" do
    test "failed is a real divergence" do
      assert [%{unit: "meilisearch.service", server: "server4", state: "failed"}] =
               diagnose(%{"meilisearch.service" => "failed"})
    end

    test "inactive is a real divergence" do
      assert [%{state: "inactive"}] = diagnose(%{"meilisearch.service" => "inactive"})
    end

    test "active is not" do
      assert [] == diagnose(%{"meilisearch.service" => "active"})
    end
  end

  describe "confirmation window — declared here, enforced by the Runner (B-1044)" do
    test "opts in to a window of at least one tick, so it means 'seen twice'" do
      assert ManagedUnit.confirm_after_ms() >= ManagedUnit.interval_ms()
    end

    test "the window outlasts the meili adoption's fully-inactive gap by orders of magnitude" do
      # The transport's stop→start is ~3 s. Anything in that range must not
      # survive the window, or the settled-`inactive` sample slips through.
      assert ManagedUnit.confirm_after_ms() > to_timeout(second: 30)
    end
  end

  describe "singleton?/0 — one writer per class (§4 invariant 1)" do
    test "the converger does not opt out of the leader gate" do
      # The Runner leader-gates unless a module exports singleton?/0 returning
      # false. ManagedUnit acts fleet-wide over RPC, so it must NOT opt out —
      # two replicas converging is exactly what B-1043 was.
      refute function_exported?(ManagedUnit, :singleton?, 0) and not ManagedUnit.singleton?()
    end
  end
end

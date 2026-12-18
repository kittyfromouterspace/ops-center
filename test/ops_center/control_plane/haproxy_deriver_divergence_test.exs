defmodule OpsCenter.ControlPlane.HAProxyDeriverDivergenceTest do
  @moduledoc """
  B-625: the pure routing-divergence core `stale_backends/3` — managed tenant
  backends whose loaded `BACKEND` line is DOWN while not mid-swap (the
  loaded-routing-diverged-from-desired signal that 503'd app.example.com 2026-07-15).
  The side effect (fingerprint invalidation / re-sync) is gated + not exercised here.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.HAProxyDeriver, as: Deriver

  defp be(slug, svname, status, server \\ "server4") do
    %{"backend" => "be_#{slug}", "svname" => svname, "status" => status, "server" => server}
  end

  defp managed(slugs), do: MapSet.new(slugs)
  defp swapping(slugs), do: MapSet.new(slugs)

  describe "stale_backends/3" do
    test "a managed tenant BACKEND that is DOWN and not swapping is stale" do
      backends = [be("example_app", "BACKEND", "DOWN")]

      assert Deriver.stale_backends(backends, managed(["example_app"]), swapping([])) == [
               "example_app"
             ]
    end

    test "an UP backend is not stale" do
      backends = [be("example_app", "BACKEND", "UP")]
      assert Deriver.stale_backends(backends, managed(["example_app"]), swapping([])) == []
    end

    test "a DOWN backend that is NOT managed is ignored (be_build_agent/be_certbot are legitimately DOWN)" do
      backends = [be("build_agent", "BACKEND", "DOWN"), be("certbot", "BACKEND", "DOWN")]
      assert Deriver.stale_backends(backends, managed(["example_app"]), swapping([])) == []
    end

    test "a DOWN backend for a project mid-swap is excluded (legitimate transient)" do
      backends = [be("example_app", "BACKEND", "DOWN")]

      assert Deriver.stale_backends(backends, managed(["example_app"]), swapping(["example_app"])) ==
               []
    end

    test "only the aggregate BACKEND line counts, not individual server-lines" do
      # A single server-line DOWN (s4) with the aggregate still UP is not a stale backend.
      backends = [be("example_app", "s4", "DOWN"), be("example_app", "BACKEND", "UP")]
      assert Deriver.stale_backends(backends, managed(["example_app"]), swapping([])) == []
    end

    test "de-dups across hosts (DOWN on both server4 and server5 → one slug)" do
      backends = [
        be("example_app", "BACKEND", "DOWN", "server4"),
        be("example_app", "BACKEND", "DOWN", "server5")
      ]

      assert Deriver.stale_backends(backends, managed(["example_app"]), swapping([])) == [
               "example_app"
             ]
    end

    test "reports multiple distinct stale managed backends" do
      backends = [be("example_app", "BACKEND", "DOWN"), be("blog", "BACKEND", "DOWN")]
      result = Deriver.stale_backends(backends, managed(["example_app", "blog"]), swapping([]))
      assert Enum.sort(result) == ["blog", "example_app"]
    end

    test "empty / malformed rows never raise" do
      assert Deriver.stale_backends([], managed(["example_app"]), swapping([])) == []

      assert Deriver.stale_backends([%{"junk" => 1}], managed(["example_app"]), swapping([])) ==
               []
    end
  end

  test "divergence_mode defaults to :shadow (log-only, per manifest §1.6)" do
    assert Deriver.divergence_mode() == :shadow
  end
end

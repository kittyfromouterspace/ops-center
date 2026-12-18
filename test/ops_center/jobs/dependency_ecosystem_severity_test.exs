defmodule OpsCenter.Jobs.DependencyEcosystemSeverityTest do
  @moduledoc """
  B-1432 — two bugs that both made the dependency board lie.

  1. ECOSYSTEM. Advisories were joined to locked packages on {name, version}
     alone. `nanoid` exists in BOTH Hex and npm, and they are unrelated
     packages: other_app's mix.lock has the Elixir nanoid 2.1.0, which
     was matched against the npm advisories for the JavaScript nanoid. The
     result was a permanent false positive that could never resolve, because
     the finding was genuinely re-produced on every sweep.

  2. SEVERITY. `severity_for_tier(:notify, _)` flattened every finding to
     :warning, so a critical advisory looked identical to a trivial one. That
     is how the ash_authentication OAuth2/OIDC account-takeover sat among ~100
     rows all rendered `warning`.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.DependencyFreshnessCheck

  defp snapshot(elixir_lock, js_lock), do: %{elixir_lock: elixir_lock, js_lock: js_lock}

  describe "ecosystem tagging" do
    test "the same name in both ecosystems yields two distinct pairs" do
      pairs =
        DependencyFreshnessCheck.build_version_pairs(snapshot(%{"nanoid" => "2.1.0"}, %{"nanoid" => "3.3.18"}))

      assert %{name: "nanoid", version: "2.1.0", ecosystem: :elixir} in pairs
      assert %{name: "nanoid", version: "3.3.18", ecosystem: :javascript} in pairs
    end

    test "an npm advisory does not match the Hex package of the same name" do
      # The exact other_app case. The advisory is npm nanoid 2.1.0; the
      # lock has HEX nanoid 2.1.0. Same name, same version, different package.
      pairs = DependencyFreshnessCheck.build_version_pairs(snapshot(%{"nanoid" => "2.1.0"}, %{}))
      pair_set = MapSet.new(pairs, &{&1.name, &1.version, &1.ecosystem})

      refute MapSet.member?(pair_set, {"nanoid", "2.1.0", :javascript}),
             "an npm advisory matched a Hex package — the B-1432 false positive"

      assert MapSet.member?(pair_set, {"nanoid", "2.1.0", :elixir})
    end

    test "a missing lock section contributes nothing rather than raising" do
      assert DependencyFreshnessCheck.build_version_pairs(snapshot(nil, nil)) == []

      assert DependencyFreshnessCheck.build_version_pairs(snapshot(%{"ash" => "3.33.0"}, nil)) ==
               [
                 %{name: "ash", version: "3.33.0", ecosystem: :elixir}
               ]
    end
  end
end

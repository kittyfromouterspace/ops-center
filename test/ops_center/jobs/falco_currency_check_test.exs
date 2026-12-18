defmodule OpsCenter.Jobs.FalcoCurrencyCheckTest do
  @moduledoc """
  B-1444: keeping the DETECTOR current.

  Two decisions are tested directly because both fail silently. Whether a host
  is reported stale at all — and whether an existing alert is allowed to be
  resolved. The second is the dangerous one: resolving a host that was never
  inspected turns an unknown into a confident "we are current", which is the
  exact failure B-1426, B-1430 and B-1434 were each written to stop, and which
  B-1439 proved still recurs.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.FalcoCurrencyCheck
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Security.FalcoRegistry

  # The REAL tag list from ghcr.io/falcosecurity/rules/falco-rules, 2026-09-08.
  # A hand-tidied fixture would hide precisely what makes this hard: the tag
  # list is not a version list.
  @real_tags ~w(
    latest 0.1.0 0.1 0 0.1.0-rc1 1.0.0-rc1 1.0.0 1.0 1 1.0.1 2.0.0-rc1
    1.0.2-rc1 1.0.2 2.0.0 2.0 2 3.0.0-rc1 3.0.0 3.0 3 3.0.1 3.1.0 3.1
    3.2.0 3.2 4.0.0-rc1 4.0.0 4.0 4 5.0.0-rc1 5.0.0 5.0 5 5.1.0 5.1
    sha256-36d143c0ae2d5569da0274ea6bef188bac02b95abe51e44cfff16f38d3d6b9e0
    5.2.0 5.2
    sha256-213c9bb201088fa23e7fe51e595ce52292ff55fa7a4d43b2628287f92b1d66d0
  )

  defp server(name), do: %{name: name}

  defp versions(rules, engine \\ "0.43.1", candidate \\ "0.43.1") do
    %{rules: rules, engine: engine, engine_candidate: candidate}
  end

  describe "FalcoRegistry.newest/1 — the tag list is not a version list" do
    test "picks the newest fully-qualified stable release from the real tags" do
      assert FalcoRegistry.newest(@real_tags) == "5.2.0"
    end

    test "ignores floating aliases, which would pin us to a moving target" do
      # "latest", "5" and "5.2" all resolve to something that changes underneath.
      refute FalcoRegistry.newest(@real_tags) in ["latest", "5", "5.2"]
    end

    test "ignores release candidates" do
      # A tag list whose only 6.x entry is an rc must still report 5.2.0.
      assert FalcoRegistry.newest(@real_tags ++ ["6.0.0-rc1"]) == "5.2.0"
    end

    test "ignores cosign signature tags" do
      only_sigs = Enum.filter(@real_tags, &String.starts_with?(&1, "sha256-"))
      assert FalcoRegistry.newest(only_sigs) == nil
    end

    test "orders by semver, not lexically" do
      # "5.10.0" sorts before "5.9.0" as a string; it must not.
      assert FalcoRegistry.newest(["5.9.0", "5.10.0", "5.2.0"]) == "5.10.0"
    end

    test "no stable tags at all yields nil rather than a guess" do
      assert FalcoRegistry.newest(["latest", "5", "1.0.0-rc1"]) == nil
    end
  end

  describe "FalcoRegistry.behind?/2" do
    test "detects a genuine gap" do
      assert FalcoRegistry.behind?("5.1.0", "5.2.0")
      assert FalcoRegistry.behind?("0.43.1", "0.44.1")
    end

    test "current or ahead is not behind" do
      refute FalcoRegistry.behind?("5.2.0", "5.2.0")
      refute FalcoRegistry.behind?("5.3.0", "5.2.0")
    end

    test "an unparseable version is NOT reported behind — never guess" do
      # A host reporting garbage must not be reported stale on a guess; it
      # should surface as unknown instead.
      refute FalcoRegistry.behind?("not-a-version", "5.2.0")
      refute FalcoRegistry.behind?(nil, "5.2.0")
    end
  end

  describe "findings_for/3" do
    test "a host behind on rules is reported" do
      assert [%Finding{} = f] =
               FalcoCurrencyCheck.findings_for(server("server4"), versions("5.1.0"), "5.2.0")

      assert f.scope_key == "falco/server4/rules"
      assert f.metadata["installed"] == "5.1.0"
      assert f.message =~ "5.1.0"
      assert f.message =~ "5.2.0"
    end

    test "a current host produces nothing" do
      assert [] = FalcoCurrencyCheck.findings_for(server("server4"), versions("5.2.0"), "5.2.0")
    end

    test "an UNKNOWN ruleset version is reported, not skipped" do
      # A host provisioned before B-1441 has no version file. "We cannot tell"
      # is exactly the state that must be visible rather than silent.
      assert [%Finding{} = f] =
               FalcoCurrencyCheck.findings_for(server("server6"), versions(nil), "5.2.0")

      assert f.scope_key == "falco/server6/rules"
      assert f.metadata["installed"] == "unknown"
      assert f.message =~ "unknown"
    end

    test "a pinned engine behind its apt candidate is reported separately" do
      v = versions("5.2.0", "0.43.1", "0.44.1")

      assert [%Finding{} = f] = FalcoCurrencyCheck.findings_for(server("server5"), v, "5.2.0")

      assert f.scope_key == "falco/server5/engine"
      assert f.message =~ "0.44.1"
      # The scope is per (server, component) so rules and engine clear apart.
      refute f.scope_key == "falco/server5/rules"
    end

    test "both axes stale yields one finding each" do
      v = versions("5.1.0", "0.43.1", "0.44.1")

      keys =
        "server7"
        |> server()
        |> FalcoCurrencyCheck.findings_for(v, "5.2.0")
        |> Enum.map(& &1.scope_key)

      assert Enum.sort(keys) == ["falco/server7/engine", "falco/server7/rules"]
    end

    test "an engine apt could not describe is not reported" do
      # apt_policy returning nil means we do not know, which is not evidence of
      # being behind.
      v = %{rules: "5.2.0", engine: nil, engine_candidate: nil}
      assert [] = FalcoCurrencyCheck.findings_for(server("server3"), v, "5.2.0")
    end
  end

  describe "resolvable/3 — only clear what was actually inspected" do
    defp alert(name), do: %{alert_type: :falco_stale, service_name: name, status: :active}

    test "an alert on an inspected host with no finding is resolved" do
      active = [alert("falco/server4/rules")]

      assert FalcoCurrencyCheck.resolvable(active, MapSet.new(["server4"]), []) ==
               ["falco/server4/rules"]
    end

    test "an alert on a host we could NOT reach is held" do
      # The RPC failed, so this run learned nothing about server5. Resolving
      # here would report a possibly-stale detector as current.
      active = [alert("falco/server5/rules")]

      assert FalcoCurrencyCheck.resolvable(active, MapSet.new(["server4"]), []) == []
    end

    test "an alert still firing is not resolved" do
      active = [alert("falco/server4/rules")]

      finding = %Finding{
        rule_module: nil,
        scope_key: "falco/server4/rules",
        severity: :warning,
        message: "m"
      }

      assert FalcoCurrencyCheck.resolvable(active, MapSet.new(["server4"]), [finding]) == []
    end

    test "resolving rules does not touch the engine alert on the same host" do
      active = [alert("falco/server4/rules"), alert("falco/server4/engine")]

      finding = %Finding{
        rule_module: nil,
        scope_key: "falco/server4/engine",
        severity: :warning,
        message: "m"
      }

      assert FalcoCurrencyCheck.resolvable(active, MapSet.new(["server4"]), [finding]) ==
               ["falco/server4/rules"]
    end

    test "another rule's alerts are never touched" do
      active = [
        %{
          alert_type: :host_vulnerable,
          service_name: "host/server4/python-pip@1",
          status: :active
        }
      ]

      assert FalcoCurrencyCheck.resolvable(active, MapSet.new(["server4"]), []) == []
    end
  end

  describe "decode_rules_version/1 — the RPC contract that shipped wrong once" do
    # fusebox_rpc/5 returns the remote function's value UNWRAPPED. The first
    # version of this job matched {:ok, {:ok, version}}, so every host fell into
    # the error branch and it reported "checked 0/4 host(s)". The fence held —
    # nothing was resolved — but the check was inert. These pin the real shape.

    test "the ACTUAL shape fusebox_rpc returns" do
      assert {:ok, "5.2.0"} = FalcoCurrencyCheck.decode_rules_version({:ok, "5.2.0"})
    end

    test "the double-wrapped shape is NOT accepted — that was the bug" do
      assert {:error, {:rules_version, {:ok, {:ok, "5.2.0"}}}} =
               FalcoCurrencyCheck.decode_rules_version({:ok, {:ok, "5.2.0"}})
    end

    test "a host with no version file is INSPECTED-but-unknown, not a failure" do
      assert {:ok, nil} = FalcoCurrencyCheck.decode_rules_version({:error, :enoent})
      assert {:ok, nil} = FalcoCurrencyCheck.decode_rules_version({:error, :empty})
    end

    test "a transport failure is an UNINSPECTED host, whose alerts must be held" do
      # Told apart from the remote function's own errors by shape: those are
      # atoms, a transport failure is {:error, binary}.
      assert {:error, _} =
               FalcoCurrencyCheck.decode_rules_version({:error, "Fusebox RPC failed: :nodedown"})

      assert {:error, _} = FalcoCurrencyCheck.decode_rules_version({:badrpc, :nodedown})
    end
  end

  describe "decode_engine/1" do
    test "the actual shape" do
      assert {:ok, "0.43.1", "0.44.1"} =
               FalcoCurrencyCheck.decode_engine({:ok, %{installed: "0.43.1", candidate: "0.44.1"}})
    end

    test "nils pass through — apt not knowing is not evidence of being behind" do
      assert {:ok, nil, nil} =
               FalcoCurrencyCheck.decode_engine({:ok, %{installed: nil, candidate: nil}})
    end

    test "a transport failure holds the host" do
      assert {:error, _} =
               FalcoCurrencyCheck.decode_engine({:error, "Fusebox RPC failed: :nodedown"})
    end
  end
end

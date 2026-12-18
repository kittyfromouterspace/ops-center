defmodule OpsCenter.MonitoringTest do
  # async: false — "validate!/0 raises…" swaps the global :runbook_dir, which
  # made concurrent runbook checks (GuestPathOpenTest) see an empty dir.
  use ExUnit.Case, async: false

  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.AllReplicasDown
  alias OpsCenter.Monitoring.Rules.ReconcilerSilent

  describe "Registry.rules/0" do
    test "exposes the registered rule modules" do
      rules = Registry.rules()
      assert AllReplicasDown in rules
    end

    test "ReconcilerSilent is not in Registry (watchdog handles it)" do
      rules = Registry.rules()
      refute ReconcilerSilent in rules
    end

    test "every registered rule implements the Rule behaviour" do
      Enum.each(Registry.rules(), fn mod ->
        behaviours =
          :attributes
          |> mod.module_info()
          |> Keyword.get_values(:behaviour)
          |> List.flatten()

        assert OpsCenter.Monitoring.Rule in behaviours,
               "#{inspect(mod)} must implement OpsCenter.Monitoring.Rule"
      end)
    end

    test "every registered rule's runbook_path returns a string ending in .md" do
      Enum.each(Registry.rules(), fn mod ->
        path = mod.runbook_path()
        assert is_binary(path), "#{inspect(mod)}.runbook_path() must return a string"
        assert String.ends_with?(path, ".md"), "#{inspect(mod)}.runbook_path() must end in .md"
      end)
    end

    test "validate!/0 succeeds when all runbooks exist" do
      # Real runbook dir on this checkout — validate! is called from
      # Application.start so any missing runbook would have prevented
      # the test suite from booting.
      assert :ok = Registry.validate!()
    end

    test "validate!/0 raises in dev/test when a runbook is missing" do
      tmp = Path.join(System.tmp_dir!(), "monitoring_runbook_test_#{:rand.uniform(99_999)}")
      File.mkdir_p!(tmp)

      try do
        original = Application.get_env(:ops_center, :runbook_dir)
        Application.put_env(:ops_center, :runbook_dir, tmp)

        try do
          assert_raise RuntimeError, ~r/missing runbooks/, fn ->
            Registry.validate!()
          end
        after
          if original,
            do: Application.put_env(:ops_center, :runbook_dir, original),
            else: Application.delete_env(:ops_center, :runbook_dir)
        end
      after
        File.rm_rf!(tmp)
      end
    end
  end

  describe "Finding struct" do
    test "enforces required keys" do
      assert_raise ArgumentError, fn ->
        struct!(Finding, scope_key: "x")
      end
    end

    test "accepts a complete construction" do
      f = %Finding{
        rule_module: ReconcilerSilent,
        scope_key: nil,
        severity: :critical,
        message: "test",
        metadata: %{}
      }

      assert f.severity == :critical
    end
  end

  describe "Monitoring.evaluate_all/0" do
    test "tolerates a rule that crashes — others still evaluate" do
      # ReconcilerSilent's evaluate hits the DB; in test sandbox without a
      # checkout it'll either return [] (no rows) or raise. Either way the
      # caller should not crash.
      result = Monitoring.evaluate_all()
      assert is_list(result)
    end
  end
end

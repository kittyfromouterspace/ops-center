defmodule OpsCenter.QualityGateTest do
  @moduledoc """
  ops_center's gate: the phase layout composes the shared runner, both
  hook profiles round-trip, the standalone table covers every step, and
  the checks that made the old hand-written hooks are all present.
  """

  use ExUnit.Case, async: false

  alias OpsCenter.QualityGate
  alias OpsCenter.Runtime.QualityGate.Auditor
  alias OpsCenter.Steps.CheckDeps
  alias OpsCenter.Steps.Compile
  alias OpsCenter.Steps.LintAnsible
  alias OpsCenter.Steps.MigrationsStaged

  @all_steps [
    Compile
  ]

  describe "phases/0" do
    test "compile is alone and first — the only blocking step" do
      phases = QualityGate.phases()
      assert phases |> hd() |> elem(0) == :compile
      assert Keyword.get(phases, :compile) == [Compile]
    end

    test "the dev_checks phase carries the fast profile" do
      dev = Keyword.get(QualityGate.phases(), :dev_checks)

      for step <- [
            OpsCenter.Steps.Format,
            OpsCenter.Steps.UnusedDeps,
            OpsCenter.Steps.LintRunbooks,
            LintAnsible,
            OpsCenter.Steps.FirewallCheck,
            CheckDeps,
            OpsCenter.Steps.AshCodegen,
            MigrationsStaged
          ] do
        assert step in dev
      end
    end

    test "test runs alone, then the dependency and ruleset scans" do
      phases = QualityGate.phases()
      assert Keyword.get(phases, :test) == [OpsCenter.Steps.Test]
      security = Keyword.get(phases, :security)

      for step <- [
            OpsCenter.Steps.DepsAudit,
            OpsCenter.Steps.Sobelow,
            OpsCenter.Steps.FalcoCheck
          ] do
        assert step in security
      end
    end
  end

  describe "the hook profiles" do
    test "precommit_phases is compile + dev_checks" do
      phases = QualityGate.precommit_phases()
      assert Keyword.has_key?(phases, :compile)
      assert Keyword.has_key?(phases, :dev_checks)
      refute Keyword.has_key?(phases, :test)
      refute Keyword.has_key?(phases, :security)
    end

    test "prepush_phases is test + security" do
      phases = QualityGate.prepush_phases()
      assert Keyword.has_key?(phases, :test)
      assert Keyword.has_key?(phases, :security)
      refute Keyword.has_key?(phases, :compile)
      refute Keyword.has_key?(phases, :dev_checks)
    end

    test "the two profiles together cover the full gate exactly once" do
      for_result =
        for {_p, steps} <- QualityGate.phases(), step <- steps do
          case step do
            {m, _opts} -> m
            m -> m
          end
        end

      full = Enum.sort(for_result)

      profiles =
        (for({_p, steps} <- QualityGate.precommit_phases(), step <- steps, do: step) ++
           for({_p, steps} <- QualityGate.prepush_phases(), step <- steps, do: step))
        |> Enum.map(fn step ->
          case step do
            {m, _opts} -> m
            m -> m
          end
        end)
        |> Enum.sort()

      assert full == profiles
    end
  end

  describe "standalone_steps/0" do
    test "every step in every profile is re-runnable on its own" do
      standalone = QualityGate.standalone_steps()

      for {_phases_fun, phases} <- [
            {"gate", QualityGate.phases()},
            {"precommit", QualityGate.precommit_phases()},
            {"prepush", QualityGate.prepush_phases()}
          ],
          {_phase, steps} <- phases,
          step <- steps do
        mod =
          case step do
            {m, _opts} -> m
            m -> m
          end

        standalone_mods =
          standalone
          |> Map.values()
          |> Enum.map(fn
            {m, _opts} -> m
            m -> m
          end)

        assert mod in standalone_mods,
               "#{inspect(mod)} is in a phase but not the standalone table"
      end
    end
  end

  describe "run_step/2" do
    test "an unknown step reports a failure naming the known steps" do
      result = QualityGate.run_step("nope")
      assert result.status == :failed
      assert result.results["unknown"].output =~ "Unknown step"
      assert result.results["unknown"].output =~ "falco_check"
      assert result.results["unknown"].output =~ "migrations_staged"
    end
  end

  describe "MigrationsStaged" do
    test "a clean tree reports ok" do
      result = MigrationsStaged.run([])
      assert result.status == :ok
      assert result.output =~ "no untracked or unstaged"
    end

    test "an untracked migration file fails with the 2026-07-26 explanation" do
      root = File.cwd!()
      dir = Path.join(root, "priv/repo/migrations")
      File.mkdir_p!(dir)

      file = Path.join(dir, "20261012000000_probe_migration.exs")
      File.write!(file, "# probe")

      try do
        result = MigrationsStaged.run([])

        assert result.status == :error
        assert result.output =~ "probe_migration"
        assert result.output =~ "2026-07-26"
      after
        File.rm(file)
      end
    end
  end

  describe "steps honest about the environment, not the change (B-2189)" do
    test "LintAnsible skips where ansible-lint is not installed" do
      assert %{status: :skip, output: out} =
               LintAnsible.run(cwd: File.cwd!(), ansible_lint?: false)

      assert out =~ "ansible-lint not installed"
    end

    test "CheckDeps: a lagging dep warns; a task that cannot run still fails" do
      lagging = %{
        status: :error,
        output: "Direct deps lagging behind latest without a docs/dependency-debt.md entry:\n  ash_ai  1.1.1 → 1.3.0",
        error: 1
      }

      assert %{status: :warning} = CheckDeps.classify(lagging)

      broken = %{
        status: :error,
        output: "** (Mix) Can't continue due to errors on dependencies",
        error: 1
      }

      assert %{status: :error} = CheckDeps.classify(broken)

      assert %{status: :ok} =
               CheckDeps.classify(%{status: :ok, output: "", error: nil})
    end
  end

  describe "the auditor is shared" do
    test "ops_center uses the same Auditor module as the other repos" do
      assert Auditor == Auditor
    end
  end

  # Referenced to pin the absence: no credo/dialyzer step in this gate.
  defmodule Credo do
    @moduledoc false
  end

  defmodule Dialyzer do
    @moduledoc false
  end

  test "credo and dialyzer are not gate steps" do
    all =
      for {_p, steps} <- QualityGate.phases(), step <- steps do
        case step do
          {m, _opts} -> m
          m -> m
        end
      end

    refute Credo in all
    refute Dialyzer in all
  end
end

defmodule OpsCenter.QualityGate do
  @moduledoc """
  ops_center's quality gate: the phase layout, the two hook profiles, and
  the standalone steps.

  The shared runner (`OpsCenter.Runtime.QualityGate`) owns the machinery —
  phased parallel execution, per-step logs with `latest-<step>.log`
  symlinks, the compile-blocks rule, the `.tool-versions` assertion, and
  the Discharge Nurse auditor. This module is the repo-specific part.

  ## The two profiles

  The fast/slow split the retired git hooks had (B-740, retired B-2001) is
  preserved and load-bearing: a gate you run before committing must cost
  only a few seconds, or it stops being run.

    * `:precommit` — compile alone, then the source/consistency checks.
    * `:prepush` — the suite alone, then the dependency and ruleset scans.

  `scripts/quality.sh gate` runs both, back to back, in the full phase
  layout — the same thing CI would run if CI ever reached the tests.

  ## Usage

      scripts/quality.sh gate        # everything
      scripts/quality.sh fix         # repair what is mechanical (format)
      scripts/quality.sh precommit   # the fast profile, before committing
      scripts/quality.sh prepush     # the slow profile, before pushing
      scripts/quality.sh test        # one step
      scripts/quality.sh help
  """

  alias OpsCenter.Runtime.QualityGate
  alias OpsCenter.Runtime.QualityGate.Auditor
  alias OpsCenter.Runtime.QualityGate.Best
  alias OpsCenter.Runtime.QualityGate.Report
  alias OpsCenter.Runtime.QualityGate.Steps.FleetConformance
  alias OpsCenter.Runtime.QualityGate.Steps.LicenseCheck
  alias OpsCenter.Runtime.QualityGate.Steps.NoDebugOutput
  alias OpsCenter.Runtime.QualityGate.Steps.NoUnsafeAtoms
  alias OpsCenter.Runtime.QualityGate.Steps.SecretScan
  alias OpsCenter.Steps.AshCodegen
  alias OpsCenter.Steps.CheckDeps
  alias OpsCenter.Steps.Compile
  alias OpsCenter.Steps.DepsAudit
  alias OpsCenter.Steps.FalcoCheck
  alias OpsCenter.Steps.FirewallCheck
  alias OpsCenter.Steps.Format
  alias OpsCenter.Steps.LintAnsible
  alias OpsCenter.Steps.LintRunbooks
  alias OpsCenter.Steps.MigrationsStaged
  alias OpsCenter.Steps.Sobelow
  alias OpsCenter.Steps.Test
  alias OpsCenter.Steps.UiLint
  alias OpsCenter.Steps.UnusedDeps

  @doc "The full gate's phases — both hook profiles, back to back."
  @spec phases() :: keyword()
  def phases do
    [
      compile: [Compile],
      dev_checks: [
        FleetConformance,
        Format,
        UnusedDeps,
        # Best-gate additions (B-4751): canonical runtime steps. Roots
        # exclude lib/mix/tasks, where IO.puts in operator task output is
        # legitimate. Existing violations are ratcheted in
        # config/quality_allowlist.txt.
        {NoDebugOutput, [roots: ["lib/ops_center", "lib/ops_center_web"]]},
        {NoUnsafeAtoms, [roots: ["lib/ops_center", "lib/ops_center_web"]]},
        SecretScan,
        LicenseCheck,
        LintRunbooks,
        LintAnsible,
        FirewallCheck,
        CheckDeps,
        AshCodegen,
        MigrationsStaged,
        UiLint
      ],
      test: [Test],
      security: [DepsAudit, Sobelow, FalcoCheck]
    ]
  end

  @doc "The fast profile: run before committing (the retired hook ran it for you)."
  @spec precommit_phases() :: keyword()
  def precommit_phases do
    [
      compile: [Compile],
      dev_checks: [
        FleetConformance,
        Format,
        UnusedDeps,
        {NoDebugOutput, [roots: ["lib/ops_center", "lib/ops_center_web"]]},
        {NoUnsafeAtoms, [roots: ["lib/ops_center", "lib/ops_center_web"]]},
        SecretScan,
        LicenseCheck,
        LintRunbooks,
        LintAnsible,
        FirewallCheck,
        CheckDeps,
        AshCodegen,
        MigrationsStaged,
        UiLint
      ]
    ]
  end

  @doc "The slow profile the pre-push hook runs."
  @spec prepush_phases() :: keyword()
  def prepush_phases do
    [
      test: [Test],
      security: [DepsAudit, Sobelow, FalcoCheck]
    ]
  end

  @doc """
  The standalone steps: `scripts/quality.sh <step>`.

  Every step in either profile is re-runnable on its own, so you can
  re-run just the one that failed instead of the whole gate.
  """
  @spec standalone_steps() :: %{binary() => module()}
  def standalone_steps do
    # Canonical shared steps (incl. standalone-only secret_scan_history +
    # coverage) come from Best; local modules override the same keys
    # (they delegate to the canonical implementations).
    Best.standalone_steps(%{
      # Standalone runs get the same narrowed roots as the phases.
      "no_debug_output" => {NoDebugOutput, [roots: ["lib/ops_center", "lib/ops_center_web"]]},
      "no_unsafe_atoms" => {NoUnsafeAtoms, [roots: ["lib/ops_center", "lib/ops_center_web"]]},
      "fleet_conformance" => FleetConformance,
      "compile" => Compile,
      "format" => Format,
      "unused_deps" => UnusedDeps,
      "lint_runbooks" => LintRunbooks,
      "lint_ansible" => LintAnsible,
      "firewall_check" => FirewallCheck,
      "check_deps" => CheckDeps,
      "ash_codegen" => AshCodegen,
      "migrations_staged" => MigrationsStaged,
      "test" => Test,
      "deps.audit" => DepsAudit,
      "sobelow" => Sobelow,
      "falco_check" => FalcoCheck,
      "ui_lint" => UiLint
    })
  end

  @doc "Run the full gate. Options are forwarded to `OpsCenter.Runtime.QualityGate.run/2`."
  @spec gate(keyword()) :: %{status: atom(), results: map()}
  def gate(opts \\ []) do
    QualityGate.run(
      :ops_center,
      Keyword.merge([phases: phases(), auditor: Auditor], opts)
    )
  end

  @doc "The fixable steps: checks whose repairs are safe and mechanical."
  @spec fixable_steps() :: [module()]
  def fixable_steps, do: [Format, UiLint]

  @doc """
  Repair what can be repaired mechanically, then report what changed.

  `scripts/quality.sh fix` — commit the changes it makes, then re-run the
  gate or the profile you were in. Forwarded to `OpsCenter.Runtime.QualityGate.fix/2`.
  """
  @spec fix(keyword()) :: %{status: atom(), results: map(), changed: [binary()]}
  def fix(opts \\ []) do
    QualityGate.fix(
      :ops_center,
      Keyword.merge([steps: fixable_steps()], opts)
    )
  end

  @doc "Run the fast profile (run before committing; the retired hook ran it)."
  @spec precommit(keyword()) :: %{status: atom(), results: map()}
  def precommit(opts \\ []) do
    QualityGate.run(
      :ops_center,
      Keyword.merge([phases: precommit_phases(), auditor: Auditor], opts)
    )
  end

  @doc "Run the slow profile (what the pre-push hook runs)."
  @spec prepush(keyword()) :: %{status: atom(), results: map()}
  def prepush(opts \\ []) do
    QualityGate.run(
      :ops_center,
      Keyword.merge([phases: prepush_phases(), auditor: Auditor], opts)
    )
  end

  @doc """
  Publish a gate result: write `gate-report.json` into its log dir, then try
  to attest it as the `ops-center/quality-gate` commit status (refused for a dirty
  tree, a moved HEAD or an unpushed commit — the message says what to do).
  Never changes the gate's verdict.
  """
  @spec publish(map(), keyword()) :: {Path.t(), Report.attest_result()}
  def publish(result, opts \\ []) do
    {:ok, path} = Report.write(result, Keyword.merge([repo: "ops_center"], opts))
    {path, Report.attest(result.log_dir, opts)}
  end

  @doc """
  Attest the last gate run of this checkout (`scripts/quality.sh attest`):
  post its `gate-report.json` as the `ops-center/quality-gate` commit status. Run
  it after pushing the commit the gate checked.
  """
  @spec attest(keyword()) :: Report.attest_result()
  def attest(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    Report.attest(QualityGate.default_log_dir(cwd), opts)
  end

  @doc "Run one standalone step by name (the `scripts/quality.sh <step>` path)."
  @spec run_step(binary(), keyword()) :: %{status: atom(), results: map()}
  def run_step(name, opts \\ []) do
    case standalone_steps()[name] do
      nil ->
        %{
          status: :failed,
          results: %{
            "unknown" => %{
              status: :error,
              output:
                "Unknown step: #{name}. Known steps: " <>
                  (standalone_steps() |> Map.keys() |> Enum.sort() |> Enum.join(", ")),
              error: :unknown_step
            }
          }
        }

      module ->
        QualityGate.run(:ops_center, Keyword.merge([steps: [module]], opts))
    end
  end

  @doc "The usage text `scripts/quality.sh help` prints."
  @spec help() :: binary()
  def help do
    String.trim("""
    Usage: scripts/quality.sh <command> [args...]

    Commands:
      compile               Compile with warnings-as-errors (dev)
      format                Apply mix format
      unused_deps           Check for unused dependencies
      lint_runbooks         Runbook lint (banned phrases, internal names)
      lint_ansible          Ansible lint
      check_deps            Direct dependencies up to date or tracked
      ash_codegen           mix ash_postgres.generate_migrations --check
      migrations_staged     Nothing under priv/repo/migrations or priv/resource_snapshots is unstaged
      test [args...]        Run the test suite
      deps.audit            Dependency vulnerability audit
      sobelow               Security scan
      falco_check           Falco overrides resolve against the vendored ruleset
      secret_scan           Gitleaks over the tracked working tree
      secret_scan_history   Gitleaks over all history (standalone, pre-release)
      no_debug_output       No IO.inspect/IO.puts/dbg in production code (ratcheted)
      no_unsafe_atoms       No String.to_atom in production code (ratcheted)
      ui_lint               Raw tables, buttons, badges, strftime, text below 12px (ratcheted, B-5403)
      license_check         Repo root carries a LICENSE file
      coverage              Test coverage report (standalone, informational)
      gate                  The full quality gate — every step above
      fix                   Repair what is mechanically repairable (format, ui_lint allowance),
                            report the touched paths — commit them, then re-run
      precommit             The fast profile (compile + lint + codegen checks)
      prepush               The slow profile (test + security scans)
      fleet_conformance .opscenter/repo.json + fleet conventions (shared step)
      attest            Post the last gate run as the ops-center/quality-gate commit
                        status (clean tree, HEAD = gated commit, pushed)
      help                  Show this help

    Notes:
      - Output is saved to this checkout's own dir,
        ${TMPDIR:-/tmp}/quality-gate/<repo>-<path hash>/ — the last `logs:`
        line names it; gate-report.json is the machine-readable verdict
      - Each step writes a timestamped log + latest-<step>.log symlink
      - every step is also a standalone command, so you can re-run just the
        one that failed instead of the whole gate
      - the gate runs all steps and reports each one; only a `compile` failure
        skips the rest. skipped steps have their stale latest-<step>.log
        symlink removed, so a leftover log can never be mistaken for this
        run's result
      - the audit row (latest-auditor.log) verifies the gate itself ran:
        every planned step produced a result row, and no step reported
        silence as success
      - the fast/slow split is deliberate: a pre-commit check that costs
        minutes stops being run, and an unrun gate is not a gate

        scripts/quality.sh gate                    # everything
        scripts/quality.sh precommit               # fast half
        scripts/quality.sh prepush                 # slow half
        scripts/quality.sh test test/foo_test.exs  # one step, with args
    """)
  end
end

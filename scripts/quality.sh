#!/usr/bin/env bash
set -euo pipefail

# ops_center's quality gate.
#
# The runner (phased parallel execution, per-step logs with
# latest-<step>.log symlinks, the compile-blocks rule, the Discharge
# Nurse auditor, the .tool-versions assertion) lives in ops_center_runtime:
# OpsCenter.Runtime.QualityGate. This repo owns the STEPS — which checks
# exist and how they run — in lib/ops_center/steps/.
#
# The fast/slow split the old .githooks scripts had is preserved as the
# `precommit` and `prepush` profiles: a pre-commit gate that costs
# minutes gets bypassed with --no-verify, and a bypassed gate is not a
# gate (B-740).
#
# NOTE: --no-start. The gate process itself must not hold a database
# session: the `test` step's `mix test` brings up its own Postgres, and
# the gate only shells out to mix.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

command="${1:-help}"

case "$command" in
  help|-h|--help)
    exec mix run --no-start -e 'IO.puts(OpsCenter.QualityGate.help())'
    ;;
  gate)
    exec mix run --no-start -e '
      IO.puts("Running full quality gate...")
      result = OpsCenter.QualityGate.gate()
      OpsCenter.Runtime.QualityGate.print_report(result)
      {report, attest} = OpsCenter.QualityGate.publish(result)
      IO.puts("report: #{report}")
      IO.puts("attest: #{elem(attest, 0)} — #{elem(attest, 1)}")
      System.halt(if result.status == :ok, do: 0, else: 1)
    '
    ;;
  attest)
    exec mix run --no-start -e '
      {outcome, message} = OpsCenter.QualityGate.attest()
      IO.puts("attest: #{outcome} — #{message}")
      System.halt(if outcome == :error, do: 1, else: 0)
    '
    ;;
  fix)
    exec mix run --no-start -e '
      result = OpsCenter.QualityGate.fix()
      OpsCenter.Runtime.QualityGate.print_report(result)

      if result.changed != [] do
        IO.puts("\nCommit these changes, then re-run: scripts/quality.sh gate")
      end

      System.halt(if result.status == :ok, do: 0, else: 1)
    '
    ;;
  precommit)
    exec mix run --no-start -e '
      result = OpsCenter.QualityGate.precommit()
      OpsCenter.Runtime.QualityGate.print_report(result)
      System.halt(if result.status == :ok, do: 0, else: 1)
    '
    ;;
  prepush)
    exec mix run --no-start -e '
      result = OpsCenter.QualityGate.prepush()
      OpsCenter.Runtime.QualityGate.print_report(result)
      System.halt(if result.status == :ok, do: 0, else: 1)
    '
    ;;
  *)
    exec mix run --no-start -e "
      result = OpsCenter.QualityGate.run_step(\"$command\", args: System.argv())
      Enum.each(result.results, fn {_name, r} -> IO.puts(String.trim_trailing(r.output)) end)
      if result[:log_dir], do: IO.puts(\"logs: #{result.log_dir}/latest-<step>.log\")
      IO.inspect(result.status, label: String.upcase(\"$command\"))
      System.halt(if result.status == :ok, do: 0, else: 1)
    "
    ;;
esac

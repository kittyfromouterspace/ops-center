defmodule OpsCenter.LogAnalysis.DiagnosticFormatTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.LogAnalysis.DiagnosticFormat

  test "formatted findings include hard contract and log-analysis playbook context" do
    finding = %LogFinding{
      rule_name: :repeated_identical_errors,
      severity: :warning,
      message: "Repeated auth failure",
      scope_key: "ops-center",
      evidence: %{
        "entries" => [
          %{
            "_time" => "2026-06-16T12:00:00Z",
            "level" => "error",
            "service" => "ops-center",
            "_msg" => "password authentication failed"
          }
        ]
      },
      stack_context: %{},
      metadata: %{"error_pattern" => "password authentication failed"}
    }

    formatted = DiagnosticFormat.format(finding)

    assert formatted =~ "## OpsCenter Hard Contract"
    assert formatted =~ "`docs/manifest.md` wins"
    assert formatted =~ "### Log-Finding Context"
    assert formatted =~ "`docs/playbook/09-log-analysis.md`"
    assert formatted =~ "## Problem"
  end

  test "a stack context reloaded from JSONB (string keys) formats instead of raising (B-1647)" do
    # What LogFinding.stack_context looks like after a DB round-trip: every
    # nested key is a string. `a.severity` on this raised KeyError and made the
    # Scanner report RepeatedIdenticalErrors as crashed every 5 minutes.
    finding = %LogFinding{
      rule_name: :repeated_identical_errors,
      severity: :warning,
      message: "server4 repeats an error",
      scope_key: "server4",
      evidence: %{"entries" => []},
      stack_context: %{
        "scope" => "server4",
        "alerts" => [
          %{
            "type" => "meili_serving_stale",
            "severity" => "warning",
            "message" => "Meili serving corpus stale on server4",
            "first_failed_at" => "2026-09-29T21:12:05Z"
          }
        ],
        "servers" => [%{"server" => "server4", "health" => "ok", "observed_version" => "abc"}],
        "recent_deploys" => [
          %{"target_version" => "abc", "phase" => "done", "started_at" => "2026-09-29T20:00:00Z"}
        ],
        "surrounding_logs" => [%{"level" => "error", "message" => "boom"}]
      },
      metadata: %{"error_pattern" => "boom"}
    }

    formatted = DiagnosticFormat.format(finding)

    assert formatted =~ "- [warning] meili_serving_stale: Meili serving corpus stale on server4"
    assert formatted =~ "- server4: ok (version: abc)"
    assert formatted =~ "- abc: done (2026-09-29 20:00)"
    assert formatted =~ "- [error] boom"
  end

  test "atomize_keys never mints atoms from stored data" do
    key = "no_such_atom_#{System.unique_integer([:positive])}"

    assert DiagnosticFormat.atomize_keys(%{key => 1, "severity" => "x"}) == %{
             key => 1,
             severity: "x"
           }
  end
end

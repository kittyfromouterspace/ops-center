# 09 — Log Analysis Diagnostic Layer

The log analysis system detects hidden problems in system and application logs, builds rich stack context around each finding, and presents agent-actionable output so that a coding agent (or human operator) can diagnose and fix the underlying issue.

The full design lives in ticket B-040 in the DB backlog (`get_backlog_item` over MCP); the markdown ticket tier was deleted in B-4728.

---

## L1. What it is (and what it is not)

The log analysis layer is a **diagnostic tool**, not an alert pipeline. It:

- Uses **typed rules** that detect specific failure modes (not raw regex on log lines)
- Builds **stack context** (project state, recent deploys, health, surrounding errors)
- Persists findings in `Domain.LogFinding` with **agent-actionable output**
- Feeds **critical findings** into the alert pipeline (`AlertManager.submit_findings/1`)
- Surfaces everything on `/log-analysis`

It is **not** "grep the logs and alert" (forbidden by M11). Each rule is a structured detector with a specific LogsQL query, typed detection logic, and a runbook.

---

## L2. Architecture

```
VictoriaLogs ──LogsQL──▶ LogAnalysis.Scanner (Oban, every 5m)
                              │
                              ▼
                     LogAnalysis.Rule behaviour
                              │
                              ▼
                    LogAnalysis.ContextBuilder
                              │
                     ┌────────┴────────┐
                     ▼                  ▼
            Domain.LogFinding     AlertManager (critical only)
                     │
                     ▼
             /log-analysis LiveView
```

Key modules:

| Module | Location | Purpose |
|---|---|---|
| `LogAnalysis.Rule` | `lib/ops_center/log_analysis/rule.ex` | Behaviour: `query/0`, `detect/1`, `runbook_path/0` |
| `LogAnalysis.Scanner` | `lib/ops_center/log_analysis/scanner.ex` | Oban worker, runs rules, persists findings |
| `LogAnalysis.ContextBuilder` | `lib/ops_center/log_analysis/context_builder.ex` | Gathers stack context per finding |
| `LogAnalysis.DiagnosticFormat` | `lib/ops_center/log_analysis/diagnostic_format.ex` | Formats agent-actionable output |
| `LogAnalysis.Registry` | `lib/ops_center/log_analysis/registry.ex` | Rule list + boot-time runbook validation |
| `Domain.LogFinding` | `lib/ops_center/domain/log_finding.ex` | Persistent Ash resource |

---

## L3. Current rules

| # | Module | Detects | Tier |
|---|---|---|---|
| 1 | `CronNotRun` | Cron job failures / missed executions | warning |
| 2 | `ErrorRateSpike` | Abnormal error rate per service (>5x baseline) | warning / critical |
| 3 | `RepeatedIdenticalErrors` | Same error repeating = stuck state | warning |
| 4 | `ConnectionFailure` | Connection refused / timeout between services | warning / critical |

---

## L4. Finding lifecycle

1. **Scanner detects** — rule's `detect/1` produces a `LogAnalysis.Finding` struct
2. **Context built** — `ContextBuilder` gathers project state, servers, alerts, deploys, surrounding logs
3. **Persisted** — upserted to `log_findings` table (deduped by `active_rule_scope` identity)
4. **Formatted** — `DiagnosticFormat` produces agent-actionable text stored in `agent_context`
5. **Alerted** (critical only) — `AlertManager.submit_findings/1` for `:critical` severity
6. **Displayed** — `/log-analysis` shows active findings with drill-down
7. **Resolved** — automatically when the pattern is no longer detected on the next scan, together with the alert a critical finding raised

Resolution needs evidence that the scan could have seen the problem (B-1465, B-84):

| Scan of the rule | What resolves |
|---|---|
| Complete: every VictoriaLogs peer answered and the result is below the rule's `limit` | Every open finding of the rule that was not re-detected, including one whose service logs nothing any more |
| Clean but cut at `limit` | Only findings whose scope appears in the returned lines (`scopes/1`) |
| Query failed, detector crashed, a peer errored or timed out | Nothing |

A rule's query matches problem lines only, so a fixed service returns no lines. That silence is the all-clear, and it only counts when the scan was complete.

---

## L5. Adding a new rule

Follow these steps in order:

### Step 1: Identify the problem pattern

Before writing code, answer three questions:

1. **What log pattern am I looking for?** Be specific — which log level, which keywords, which services?
2. **Is this a symptom or a cause?** If the underlying cause is already surfaced by an existing rule or monitoring check, a new log analysis rule is probably not needed.
3. **What stack context would an agent need to fix it?** Think about what surrounding state is relevant.

### Step 2: Write the LogsQL query

Test your query against VictoriaLogs before writing code:

```bash
# Test on local VictoriaLogs
curl -s "http://localhost:9428/select/logsql/query?query=YOUR_QUERY&start=5m&limit=50" | jq .
```

The query should be narrow enough to return relevant entries but broad enough to catch variations. Use `_msg:~"keyword"` for substring matching.

### Step 3: Write the runbook

Create `infrastructure/runbooks/<slug>.md` with the 5-section structure:

1. **Symptom** (one line)
2. **Likely Causes** (bulleted, by frequency)
3. **Diagnostic Commands** (copy-pasteable)
4. **Remediation** (least destructive first)
5. **Escalation** (when remediation fails)

### Step 4: Implement the rule module

Create `lib/ops_center/log_analysis/rules/<rule_name>.ex`:

```elixir
defmodule OpsCenter.LogAnalysis.Rules.MyRule do
  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.LogAnalysis.Finding

  @impl true
  def query, do: "level:error AND _msg:~\"my_pattern\""

  @impl true
  def detect(entries) do
    entries
    |> Enum.filter(&matches?/1)
    |> Enum.group_by(&scope/1)
    |> Enum.map(fn {scope, group} ->
      %Finding{
        rule_name: :my_rule,
        scope_key: scope,
        severity: :warning,
        message: "Description of what was found in #{scope} (#{length(group)}x)",
        evidence: Enum.take(group, 10),
        metadata: %{"count" => length(group)}
      }
    end)
  end

  @impl true
  def runbook_path, do: "my-rule.md"

  @impl true
  def description, do: "What this rule detects"

  defp matches?(entry), do: String.contains?(entry["_msg"] || "", "pattern")
  defp scope(entry), do: entry["service"] || entry["app_name"] || "unknown"
end
```

### Step 5: Register the rule

Add the module to `LogAnalysis.Registry.rules()`:

```elixir
@rules [
  # ... existing rules ...
  OpsCenter.LogAnalysis.Rules.MyRule
]
```

Boot validation will check the runbook exists (raises in dev/test, logs critical in prod).

### Step 6: Test manually

```bash
# Run the scanner once
mix eval "OpsCenter.LogAnalysis.Scanner.perform(%Oban.Job{})"
```

Check `/log-analysis` for the new findings.

### Step 7: Verify auto-resolution

The scanner resolves findings whose patterns are no longer detected. Verify:

1. The finding appears when the pattern is present
2. The finding resolves when the pattern disappears (next scan, 5 minutes)
3. No duplicate findings for the same (rule, scope) pair

---

## L6. Anti-patterns (refuse on review)

- **A rule that's just a regex on raw log lines.** If you can describe what you're looking for as a typed condition, write it as one. Grep-the-logs is fragile.
- **A rule without a runbook.** Same contract as monitoring rules — every rule needs a runbook.
- **A rule that alerts on every detection.** Most log findings are `:warning`. Only use `:critical` for findings that indicate an active user-facing problem. Let the alert pipeline handle tiering.
- **A rule that queries too broadly.** `level:error` without further scoping returns everything. Narrow your query with service names, message patterns, or time ranges.
- **A rule that duplicates a monitoring rule.** If `Monitoring.Rules.AllReplicasDown` already covers it, don't add a log analysis rule for the same thing. Log analysis fills gaps that monitoring doesn't cover.
- **Modifying `ContextBuilder` for one rule's specific needs.** Generic context is sufficient for most rules. If a rule needs specific context, put it in the rule's `metadata` and handle it in `DiagnosticFormat`.

---

## L7. Relationship to monitoring rules

| Aspect | Monitoring Rules (M) | Log Analysis Rules (L) |
|---|---|---|
| Data source | System state (DB, telemetry) | VictoriaLogs (log entries) |
| Detection type | Symptom-based (is X down?) | Pattern-based (is X failing in logs?) |
| Output | Alert (page/notify/dashboard) | Finding with agent context |
| Persistence | Alert rows | LogFinding rows with stack context |
| Run cadence | Every 1 minute | Every 5 minutes |
| Operator surface | `/monitoring` | `/log-analysis` |

Log analysis rules complement monitoring rules. If a problem is detectable from system state (health checks, metrics), use a monitoring rule. If it's only visible in log patterns (cron failures, error messages, stuck states), use a log analysis rule.

---

## L8. LiveView surface

| Page | Route | Purpose |
|---|---|---|
| Log Analysis | `/log-analysis` | Active findings with filter/drill-down |
| Finding Detail | `/log-analysis/:id` | Full diagnostic context + agent-actionable output |

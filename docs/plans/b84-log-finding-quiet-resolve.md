# B-84: a log finding resolves when its service goes fully quiet

## Problem

Playbook 09 (L4 step 7) says a log finding resolves "automatically when the
pattern is no longer detected on the next scan". On the first install a
`connection_failure` alert stayed active for nine days after a one-off crash
loop ended, and four `transport_error_class` findings stayed `new` for days.

## Mechanism

`LogAnalysis.Scanner` resolves a finding, and since B-2192 its alert, only for
a scope the scan *covered* (B-1465). Coverage is `rule.scopes(entries)`: the
services that appear in the lines the rule's own query returned. Every rule
queries problem lines only, so:

| After the incident the service logs | In `entries` | Covered | Resolves |
| --- | --- | --- | --- |
| a few matching lines, below threshold | yes | yes | yes |
| no matching lines at all (really fixed) | no | no | never |

The best outcome is the one case that cannot clear.

B-1465 had a reason to be careful: an empty result must not read as "all
clear" when the scan itself was incomplete. Two holes make an empty result
untrustworthy today:

1. `VictoriaLogs.Client.query_cluster/2` drops a peer task that timed out
   without recording it in `errors`, so a scan can look fully successful when
   a host never answered.
2. The merged result is cut at the rule's `limit`. A scope missing from a
   truncated result may simply have been cut off.

## Change

1. `query_cluster/2` records a timed-out peer as an error (`{source, :timeout}`),
   so "no errors" means every peer answered.
2. `Scanner.run_rule/1` marks a scan **complete** when the query returned no
   errors and fewer entries than the rule's limit.
3. Resolution:
   - complete scan: every open finding of that rule that was not re-detected
     (and whose persist did not fail) resolves, and the alert of that scope is
     cleared;
   - clean but truncated scan: as today, only the scopes seen in the entries;
   - failed query, crashed detector, any peer error: nothing resolves.
4. Playbook 09 L4 and the stale comment in `transport_error_class.ex` are
   brought in line.

No schema change. No rule changes its query or thresholds.

## Tests (written first)

`test/ops_center/log_analysis/scanner_test.exs`:

- a complete scan with no lines for a scope resolves that scope's finding;
- the same for an escalated alert;
- a truncated scan (entries == limit) does not resolve an unseen scope;
- an empty result with a peer error resolves nothing (existing behaviour, new
  explicit test);
- a complete scan of one rule does not touch another rule's findings.

`test/ops_center/victoria_logs/` : a peer that does not answer in time shows up
in `errors`.

## After release (install side, not part of this change)

The stale findings and the alert should clear on the first scan after the
rollout (within 5 minutes). Verify with `list_log_findings` and
`active_alerts`; no manual clearing needed.

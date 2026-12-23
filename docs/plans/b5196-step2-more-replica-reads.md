# B-5196 step 2: more report reads from the read replica

Step 1 (#89) added `OpsCenter.ReplicaRepo` and `OpsCenter.ReadRepo` and moved
the change-failure report and the step-timing statistics. This step moves more
reads that only display history and never feed a write.

## Moved

- `OpsCenter.Domain.McpToolCall` `usage_rows/1`: the `mcp_tool_usage` MCP tool
  (calls per tool over the last N days).
- `OpsCenter.Insight.Replay` `load_raw/2`: the replay report and the
  `situation_notification_shadow` tool read days of alerts, findings, incidents
  and projects. This is the heaviest read here, and it runs on demand.
- `OpsCenter.AppMetrics` `latest/2`, `series/6` and `daily/3`: the project
  page's metrics panel and trends. The panel loads when the tab opens or its
  timer fires, not on a write broadcast, so a few seconds of lag only delay a
  point that is already minutes apart.

## Not moved, and why

- `OpsCenter.Traffic.Store` `series`/`runs`/`top`: mission control re-reads
  them right after a rollup broadcast (`Traffic.broadcast_updated/1`). A
  lagging replica could miss the bucket that was just written until the next
  rollup, 5 minutes later. Moving it needs the broadcast to carry the bucket,
  or a read-your-writes guard; that is a separate step.
- `CostAllocation.Aggregator`: its reads feed `close_month/2`, which writes.
- `Insight.EntityGraph.load/0`: it feeds the situation notifier's decisions.
- Everything in `AppMetrics` and `Traffic.Store` that writes, folds or
  maintains partitions stays on `Repo`.

## Tests first

Source checks, as in step 1, so a later edit does not silently move a read
back:
- the moved functions call `ReadRepo`;
- their modules still write through `Repo`;
- `Traffic.Store` has no `ReadRepo` yet (the decision above).

The existing tests of each module keep passing. Without a replica, `ReadRepo`
reads from `Repo` inside the test sandbox.

defmodule OpsCenter.Insight.Replay.Incidents do
  @moduledoc """
  B-2621: ground truth for the situation replay.

  The `incidents` table was empty and no incident write-up covers November, so
  this list is curated from the week's tickets and the signal store. Each
  entry is sourced (`ticket`). `start`/`stop` bound the incident;
  `match` is a list of entity sets, and a situation is THIS incident's when
  it carries every entity of at least one set and is open during the window.
  `expect` is the band the incident should reach (`"P2"` means P1 or P2);
  `expect: :noise` marks known noise that should NOT reach P1/P2.

  The replay window starts at 2026-11-04 13:01Z: `alert_resolved` signals only
  exist from then, so earlier episodes have no end and can't be replayed.
  """

  @doc "The incidents of 2026-11-04..11-08."
  @spec all() :: [map()]
  def all do
    [
      %{
        name: "third-app-dns-nxdomain",
        summary: "third_app resolved no hostname (guest resolv.conf 0700); since 10-31",
        ticket: "B-2497 / B-2491",
        start: ~U[2026-11-04 13:01:00Z],
        stop: ~U[2026-11-07 08:20:00Z],
        match: [["project:third_app", "error:nxdomain"]],
        expect: "P2"
      },
      %{
        name: "fleet-write-outage-raft-wedge",
        summary:
          "pg_bouncer_pool_wedged on several hosts + patroni_member_unhealthy; error spikes 270-790x on example_app, third_app, blog_app",
        ticket: "B-2525",
        start: ~U[2026-11-05 12:26:00Z],
        stop: ~U[2026-11-05 20:01:00Z],
        match: [["alert_type:pg_bouncer_pool_wedged"], ["alert_type:patroni_member_unhealthy"]],
        expect: "P2"
      },
      %{
        name: "region-a-object-store-504",
        summary: "example_app object-store bucket 504 on every authenticated read (provider region-a backend)",
        ticket: "B-2524",
        start: ~U[2026-11-05 20:14:00Z],
        stop: ~U[2026-11-06 12:32:00Z],
        match: [
          ["project:example_app", "rule:error_rate_spike"],
          ["project:example_app", "error:gateway_timeout"]
        ],
        expect: "P2"
      },
      %{
        name: "server5-raft-wedge-11-06",
        summary: "server5 Patroni out of the majority (with rsyslogd ENOSPC in the same minute)",
        ticket: "B-2525",
        start: ~U[2026-11-06 05:25:00Z],
        stop: ~U[2026-11-06 06:30:00Z],
        # The raft wedge's own signature, or its cause: a compute host's shared rpool
        # running out (storage pressure / ENOSPC on a compute host), per coding-agent.
        match: [["alert_type:patroni_member_unhealthy"], ["server:server5", "error:enospc"]],
        expect: "P2"
      },
      %{
        name: "server5-raft-wedge-11-07",
        summary: "server5 Patroni out of the majority (with rsyslogd ENOSPC in the same minute)",
        ticket: "B-2525",
        start: ~U[2026-11-07 04:34:00Z],
        stop: ~U[2026-11-07 05:30:00Z],
        # The raft wedge's own signature, or its cause: a compute host's shared rpool
        # running out (storage pressure / ENOSPC on a compute host), per coding-agent.
        match: [["alert_type:patroni_member_unhealthy"], ["server:server5", "error:enospc"]],
        expect: "P2"
      },
      %{
        name: "server7-reboot-build-agent-down",
        summary: "planned server7 reboot took build_agent (single-homed there) down; all_replicas_down x9",
        ticket: "user reboot 2026-11-07 (third_app build re-queued after)",
        start: ~U[2026-11-07 08:00:00Z],
        stop: ~U[2026-11-07 08:15:00Z],
        match: [["project:build_agent", "alert_type:all_replicas_down"]],
        expect: "P2"
      },
      %{
        name: "server5-raft-wedge-11-08",
        summary: "server5 Patroni repeatedly out of the majority 04:57-06:14",
        ticket: "B-2525",
        start: ~U[2026-11-08 04:57:00Z],
        stop: ~U[2026-11-08 06:14:00Z],
        # The raft wedge's own signature, or its cause: a compute host's shared rpool
        # running out (storage pressure / ENOSPC on a compute host), per coding-agent.
        match: [["alert_type:patroni_member_unhealthy"], ["server:server5", "error:enospc"]],
        expect: "P2"
      },
      %{
        name: "example-app-spill-full-server7",
        summary: "example_app DuckDB merge spill_full on server7's VM + Postgrex timeouts (20.3x)",
        ticket: "B-2618",
        start: ~U[2026-11-08 10:15:00Z],
        stop: ~U[2026-11-08 10:40:00Z],
        match: [["project:example_app", "rule:error_rate_spike"]],
        expect: "P2"
      }
    ]
  end
end

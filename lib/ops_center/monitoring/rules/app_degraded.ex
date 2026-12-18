defmodule OpsCenter.Monitoring.Rules.AppDegraded do
  @moduledoc """
  B-608 (Pillar 1 of B-607): a node that is **alive-but-not-progressing** — the
  "mode B" wedge that a wall-clock heartbeat cannot see.

  Before B-608 the in-VM heartbeat's `health` was a hard-coded `"ok"`: a node
  whose BEAM is responsive and whose `heart` clock keeps ticking looks identical
  to a healthy busy one, even when it can no longer make progress — DB pool
  exhausted / leader unreachable (B-512/B-593 class), or the Oban producer has
  stalled so owned queues have work but nothing executes (B-594 class). B-608
  makes each node self-assess and post a real verdict: `app_status` `"ok"` |
  `"degraded"`, with a compact `liveness` blob behind it. This rule surfaces the
  `"degraded"` verdict.

  ## Shadow / observe-only — the point of this rule right now

  B-608 ships the verdict **observe-only**: the reconciler does NOT act on it
  until B-610. This rule is the observation surface. It ships in `:shadow`
  (dashboard-visible Alert row, tier forced to `:dashboard`/`:info`, **never
  notifies or pages**) so an operator can watch — across real deploys and
  reindexes — whether `:degraded` fires *when and only when* a node is genuinely
  stuck. That is the B-247 detection-before-auto-action discipline: we validate
  the signal before anything consumes it. The `consecutive_failures` the engine
  accumulates per tick is exactly the persistence distribution needed to set a
  data-informed threshold before B-610 graduates it out of shadow.

  ## Deliberately does NOT filter deploy windows

  Unlike `AppHeartbeatStale`, this rule does **not** exempt in-flight deploys. A
  fresh-booting node briefly reporting `:degraded` (pool warming, producers
  starting) is precisely the false-positive class the soak exists to measure —
  hiding it would defeat the validation. Post-graduation, B-610 owns the
  boot-grace / fail-soft gating; this observe-tier rule stays faithful to the raw
  verdict.

  ## Fires when

  For each non-paused project, one finding when ≥1 of its replicas posts
  `app_status == "degraded"` on its latest heartbeat. `:critical` when **every**
  replica of the project is degraded (whole project stalled, no healthy peer),
  `:warning` when a peer still reads `:ok`. Only nodes carrying the B-608
  liveness callback emit `app_status` at all (today: `example_app`); nodes without
  it report `nil` and are never matched.

  Ships in `:shadow`, then `:notify` (degraded is a progress-stall audit
  signal, not necessarily a user-facing outage — that is `AllReplicasDown` /
  `AppHeartbeatStale`; and B-610, not a page, is the actor).

  ## Shadow window (B-746)

  Originally 2026-08-01. Extended to 2026-08-14 on 2026-07-27, deliberately,
  after reading the soak.

  The evidence said the signal was not ready to graduate: all 188
  `:recreate_app_verdict` decisions came from a single replica
  (`example_app/a compute host`) in four bursts, `app_status` was `nil` on 14 of 20
  replicas (so only six were ever exercised), and **every burst self-resolved
  without intervention** — 0-for-4 on true positives by the only available
  test. The same `stalled` verdict covered a 6x severity spread (177s to
  1130s of queue age).

  B-746 splits that: the reconciler now only condemns past
  `@verdict_stall_condemn_seconds` (900s). The extended window is to see
  whether that threshold separates the benign band from the suspicious one on
  fresh data.

  This date is hardcoded on purpose, but note the trap it creates: left alone,
  the rule graduates on the CALENDAR rather than on evidence. Before it
  lapses, re-read the soak (B-746 has the queries) and move this date
  deliberately — extending it is a valid outcome, letting it expire unread is
  not.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :recycle_vm,
      note:
        "A node that beats but cannot make progress (pool exhausted / Oban producer stalled). The healthy-peer fence refuses when the cause is fleet-wide (DB leader)."
    }

  @impl true
  def runbook_path, do: "app-degraded.md"

  @impl true
  def route, do: :notify

  # B-746: extended from 2026-08-01 after the soak said the signal was not
  # ready. Re-read the evidence before moving it again — see @moduledoc.
  #
  # B-1001/B-1004: extended again from 2026-08-14, and this time for a REASON
  # THE VERDICT CANNOT CURRENTLY SURVIVE. On 2026-08-08 this rule condemned three
  # example_app replicas as degraded while app.example.com served 200 and the database
  # answered in 1–55 ms from their siblings. The three were not degraded: their
  # host's PgBouncer was at max_client_conn, so the in-VM DB probe burned its full
  # 4 s budget and the liveness snapshot ABORTED — leaving a 3-key blob (`db_ok`,
  # `db_probe_ms`, `run_queue`) with every progress field absent. The rule read
  # `db_ok: false` and condemned. That is a fifth firing and a fifth false
  # positive; B-746 already recorded 0-for-4.
  #
  # `db_ok: false` today conflates "the database is unreachable" with "I could not
  # finish measuring", and this rule cannot tell them apart. Graduating it to
  # :notify would page on that ambiguity; letting B-610 act on it would recreate
  # three healthy replicas mid-incident — the exact collateral B-474 exists to
  # prevent. Fix B-1001 (partial-snapshot marker + no verdict without the fields
  # the verdict is defined over) BEFORE this date means anything.
  @impl true
  def shadow_until, do: ~U[2026-09-15 00:00:00Z]

  @impl true
  def remediation_hint do
    "A node is BEATING but self-reports it cannot make progress (B-608 verdict " <>
      "app_status=degraded): DB pool exhausted / leader unreachable, or the Oban " <>
      "producer has stalled (owned queues have work but nothing executes). This " <>
      "has no autonomous action (B-610); the agent action is an approved recycle_vm (B-1609), " <>
      "refused when no healthy peer exists (a fleet-wide cause). Inspect the node's liveness " <>
      "blob (db_ok/db_probe_ms/producers_ok/owned_backlog) and app logs. If db_ok is false " <>
      "on ONE host's replicas only, suspect that host's PgBouncer before the leader: on the " <>
      "leader, `SELECT datname, client_addr, count(*) FROM pg_stat_activity GROUP BY 1,2` — a " <>
      "host (10.80.N.1) holding 0 for the DB while others hold theirs is a wedged pooler " <>
      "(PgBouncerPoolWedged, B-2252); the fix is restarting pgbouncer on THAT host, never " <>
      "killing the other hosts' backends. See runbook app-degraded.md."
  end

  @impl true
  def evaluate do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, intents} <- safe_read(ProjectIntent) do
      project_by_id = Map.new(projects, &{&1.id, &1})
      paused_ids = paused_project_ids(intents)
      total_by_pid = Enum.frequencies_by(replicas, & &1.project_id)

      degraded =
        replicas
        |> Enum.filter(&degraded?/1)
        |> with_server_names()

      findings(degraded, total_by_pid, project_by_id, paused_ids)
    else
      _ -> []
    end
  end

  @doc """
  Pure core: from the degraded replicas, build at most one finding per project
  (known, not paused). `:critical` when every replica of the project is degraded,
  `:warning` when a peer still serves. Separated from `evaluate/0` so tests need
  no DB.
  """
  def findings(degraded, total_by_pid, project_by_id, paused_ids) do
    degraded
    |> Enum.reject(&MapSet.member?(paused_ids, &1.project_id))
    |> Enum.group_by(& &1.project_id)
    |> Enum.flat_map(fn {project_id, degraded_replicas} ->
      case Map.get(project_by_id, project_id) do
        nil ->
          []

        project ->
          [
            build_finding(
              project,
              degraded_replicas,
              Map.get(total_by_pid, project_id, length(degraded_replicas))
            )
          ]
      end
    end)
  end

  @doc """
  True when this replica's latest in-VM verdict is `"degraded"`. Nil app_status
  (a node without the B-608 liveness callback) is never degraded here. Public for
  tests.
  """
  def degraded?(replica), do: replica.app_status == "degraded"

  defp build_finding(project, degraded_replicas, total) do
    degraded_count = length(degraded_replicas)
    all_degraded? = degraded_count >= total and total > 0
    severity = if all_degraded?, do: :critical, else: :warning

    servers = degraded_replicas |> Enum.map(&server_label/1) |> Enum.sort()
    per_server = Enum.map(degraded_replicas, &liveness_summary/1)
    scope = if all_degraded?, do: "ALL #{total}", else: "#{degraded_count}/#{total}"

    %Finding{
      rule_module: __MODULE__,
      scope_key: project.slug,
      severity: severity,
      message:
        "#{project.slug}: #{scope} replica(s) self-report app_status=degraded " <>
          "(beating but not progressing) on #{Enum.join(servers, ", ")} — B-608 " <>
          "verdict, observe-only; see app-degraded.md",
      metadata: %{
        "project_slug" => project.slug,
        "degraded_servers" => servers,
        "degraded_count" => degraded_count,
        "replica_count" => total,
        "all_replicas_degraded" => all_degraded?,
        "liveness_by_server" => per_server,
        "recommended_action" =>
          "OBSERVE-ONLY (B-608). Validate the verdict is genuine, not a deploy/boot " <>
            "blip; B-610 will own auto-action. See runbook app-degraded.md."
      }
    }
  end

  # A compact per-server snapshot of the liveness blob behind the verdict, so the
  # dashboard row is diagnosable without a DB dig. Missing/absent keys are elided.
  defp liveness_summary(replica) do
    liveness = if is_map(replica.liveness), do: replica.liveness, else: %{}

    %{
      "server" => server_label(replica),
      "db_ok" => Map.get(liveness, "db_ok"),
      "db_probe_ms" => Map.get(liveness, "db_probe_ms"),
      "producers_ok" => Map.get(liveness, "producers_ok"),
      "owned_backlog" => Map.get(liveness, "owned_backlog"),
      "run_queue" => Map.get(liveness, "run_queue")
    }
  end

  # B-2252: label replicas by server NAME. Without this the alert read
  # "server:c7387369-…, server:c7387369-…" during the 2026-10-24 a compute host incident,
  # which hid that both degraded replicas sat on the SAME host — the one clue
  # that pointed at that host's pooler. Name lookup failure keeps the id label.
  defp with_server_names(replicas) do
    case safe_read(Server) do
      {:ok, servers} ->
        names = Map.new(servers, &{&1.id, &1.name})

        Enum.map(replicas, fn r ->
          case Map.get(names, r.server_id) do
            name when is_binary(name) ->
              meta = if is_map(r.metadata), do: r.metadata, else: %{}
              %{r | metadata: Map.put_new(meta, "server_name", name)}

            _ ->
              r
          end
        end)

      _ ->
        replicas
    end
  end

  defp server_label(%{metadata: %{"server_name" => name}}) when is_binary(name) and name != "", do: name

  defp server_label(%{server_id: id}), do: "server:#{id}"
  defp server_label(_), do: "server:?"

  defp paused_project_ids(intents) do
    intents
    |> Enum.filter(&Map.get(&1, :paused, false))
    |> MapSet.new(& &1.project_id)
  end
end

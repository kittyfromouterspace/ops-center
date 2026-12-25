defmodule OpsCenter.Domain.FleetStatus do
  @moduledoc """
  Read-only MCP observability over the LIVE control-plane tables (B-320).

  The legacy `active_deployments`/`recent_deployments`/`list_deployments` MCP
  tools read the dead `deployments` table (imperative-pipeline era — the
  declarative reconciler self-deploy path never writes it; the newest row predates
  this work by weeks and `active_deployments` reported a 3-week-old phantom). And
  `list_vms`/`get_vm_logs` read the consul-era `vms` table, every row a
  decommissioned server1/server2 VM. So those tools actively MISLEAD.

  This resource has no data layer — it exposes generic read actions over the real
  source of truth: `replica_states` (heartbeat — the live VM set), `project_intents`
  (`desired_version`), `build_queue` (the build pipeline), and VictoriaLogs (logs).
  Read-only; any authenticated MCP key may call it (same lane as the other
  observability tools). Raw SQL is used over Ash reads here because the natural
  shape is a small read-only join across resources owned by different writers.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Access
  alias OpsCenter.Access.Checks.FleetOperator
  alias OpsCenter.Domain.AppReachability
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.Patroni
  alias OpsCenter.Repo
  alias OpsCenter.VictoriaLogs.Client

  actions do
    # B-2016: the DORA change-failure signal, from swap_attempts + incidents +
    # the B-738 artifact commit ranges (OpsCenter.ChangeFailure).
    action :step_timing_stats, :map do
      description "Per-step duration stats (n, p50/p90/max ms) over a project's most recent builds or harness gates, plus the `unaccounted` gap between a run's total and the sum of its steps. Step \"total\" is the whole run. The history the B-2321 deadlines derive from."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :kind, :string do
        allow_nil? true
        constraints match: ~r/^(build|gate)$/
        description ~s{Job kind: "build" (default) or "gate".}
      end

      argument :days, :integer do
        allow_nil? true
        constraints min: 1, max: 90
        description "Look-back in days (default 30)."
      end

      argument :last, :integer do
        allow_nil? true
        constraints min: 1, max: 500
        description "At most this many most-recent runs (default 20)."
      end

      argument :outcome, :string do
        allow_nil? true
        constraints match: ~r/^(ok|failed|timeout)$/
        description ~s{Which runs: "ok" (default), "failed" or "timeout".}
      end

      argument :cold, :boolean do
        allow_nil? true
        description "Cold runs (a cache had to be built) instead of warm ones (default false)."
      end

      run fn input, _context ->
        args = input.arguments

        opts =
          Enum.reject(
            [
              days: args[:days],
              last: args[:last],
              outcome: args[:outcome] && String.to_existing_atom(args[:outcome]),
              cold: args[:cold]
            ],
            fn {_k, v} -> is_nil(v) end
          )

        {:ok, OpsCenter.StepTimings.stats(args.project, args[:kind] || "build", opts)}
      end
    end

    action :change_failure_rate, :map do
      description "Change-failure rate per project over the last `days`: deploys (an artifact rolled out = the swap_attempts sharing project+target_version, converged or rolled back) and how many failed (rolled back, or a project incident opened within `window_hours` after converging and before the next deploy). Each failure carries its commit range (source_ref_from..source_ref), commit_count, incident ids, changed_paths and tickets (Ticket: trailers, B-2021); top_failed_paths and top_failed_tickets show where failed deploys concentrate. A prior for 'is this kind of change likely to hurt prod'."

      argument :project, :string do
        allow_nil? true
        description "Project slug; omit for every project."
      end

      argument :days, :integer do
        allow_nil? true
        description "Look-back in days (default 30)."
      end

      argument :window_hours, :integer do
        allow_nil? true

        description "Hours after a deploy converges in which a project incident counts against it (default 24)."
      end

      run fn input, _context ->
        OpsCenter.ChangeFailure.report(
          project: input.arguments[:project],
          days: input.arguments[:days],
          window_hours: input.arguments[:window_hours]
        )
      end
    end

    action :live_vms, {:array, :map} do
      description "List the LIVE VMs across the fleet from heartbeat truth (replica_states), per (project, server): running version, health, IP, last heartbeat. Replaces the legacy list_vms, which read the decommissioned consul vms table."

      run fn _input, context -> {:ok, scope(live_vms(), context)} end
    end

    action :deploy_status, {:array, :map} do
      description "Current deploy/convergence state per (project, server): desired_version vs observed_version, whether converged, paused, replica health (the VM process), and app_reachable (B-38: true/false/nil from the app heartbeat and the host probe; false means the app is not serving even when converged and health is ok). Answers 'what is deploying / diverged right now' from the reconciler source of truth (project_intents + replica_states). Replaces the legacy *deployments tools, which read the dead deployments table. `pending` names an update on its way even when the row reads converged (an open release step, a newer GitHub head, a reconciler hold with its end time); nil when nothing is."

      run fn _input, context -> {:ok, scope(deploy_status(), context)} end
    end

    action :active_builds, {:array, :map} do
      description ~s{Build-pipeline state from build_queue: every IN-FLIGHT build (queued / building, regardless of age — an old `building` row is a stuck build and must stay visible), plus everything that finished or failed inside the `since` window (default 24h). Per row: project, source_ref, status, artifact hash, error. `error` is truncated with an `error_truncated_bytes` count; the full text is in the app logs (get_vm_logs). Widen `since` to hunt an older failure. The real build-pipeline state, which the legacy deployment tools could not see.}

      argument :since, :string do
        allow_nil? true

        description ~s{How far back to include FINISHED builds (default "24h"). Accepts "30m", "6h", "3d", "2w". In-flight builds ignore this. Widen it to find an older failure — B-803: failures used to be returned with no time bound at all, so April stack traces came back forever and crowded out the day's real builds.}
      end

      run fn input, context ->
        with {:ok, rows} <- active_builds(input.arguments[:since]) do
          {:ok, scope(rows, context)}
        end
      end
    end

    action :vm_logs, :string do
      description "Recent log lines for a project's VMs from VictoriaLogs (queried fleet-wide). Replaces the legacy get_vm_logs, which read the dead vms table; VM/app logs now live in VictoriaLogs (unified-logging epic). Use `filter` to scope to a severity or grep for a specific error server-side (instead of pulling raw lines and grepping yourself), and `since` to widen the time window when the error is older than the default 1h."

      argument :project, :string do
        allow_nil? false
        description "Project slug (e.g. \"app_a\") — matched against the VL `service` field."
      end

      argument :limit, :integer do
        allow_nil? true
        description "Max log lines to return (default 50; up to a few thousand for analysis)."
      end

      argument :filter, :string do
        allow_nil? true

        description "Optional LogsQL fragment AND-ed into the query to filter server-side. Examples: `level:error` (errors only), `level:error OR level:warning`, `_msg:~\"timeout\"` (regex on the message), `error` (free-text). Leave empty for all lines."
      end

      argument :since, :string do
        allow_nil? true

        description ~s{Time window to look back over (default "1h"). Accepts a relative duration like "30m", "6h", "3d" or an ISO8601 timestamp. Widen this when hunting an error that may be older than the last hour.}
      end

      argument :environment, :string do
        allow_nil? true

        description ~s{B-64: "test", "live" or "none". Reads that member of the project's test/live pair (from either slug); "none" only matches a project without an environment.}
      end

      run fn input, _context ->
        args = input.arguments

        {:ok,
         vm_logs(args.project,
           limit: args[:limit] || 50,
           filter: args[:filter],
           since: args[:since],
           environment: args[:environment]
         )}
      end
    end

    # B-1740: THE agent surface for logs. Everything — host units (syslog via
    # rsyslog: patroni, haproxy, pgbouncer, fusebox, kernel, sshd, …) and every
    # VM's app logs — lands in the per-host VictoriaLogs instances; this reads
    # them, fleet-wide or one host at a time. Never SSH + journalctl.
    action :logs, :string do
      description ~s{Logs from VictoriaLogs — the one place every log on the fleet lands: host units (syslog: patroni, haproxy, pgbouncer, fusebox, systemd, kernel, sshd, …) AND every VM's app logs. Use this instead of SSH/journalctl. Combine any of: `project` (app logs of a project, the `service` field), `server` (only that host's logs — its units and its VMs), `unit` (a host syslog program, the `app_name` field, e.g. "patroni", "haproxy", "kernel", "fusebox"), `filter` (raw LogsQL, e.g. `level:error`, `_msg:~"timeout"`). At least one is required. `since` widens the window (default "1h"). Each line reads `time [server unit]` for host logs or `time [project node]` for app logs. Not sure what exists? Call list_log_sources first.}

      argument :project, :string do
        allow_nil? true

        description "Project slug (e.g. \"coding_agent\") — its app logs (the VL `service` field)."
      end

      argument :server, :string do
        allow_nil? true

        description "Fleet host (e.g. \"server4\") — only that host's logs: its own units and the VMs it runs."
      end

      argument :unit, :string do
        allow_nil? true

        description ~s{Host syslog program (the VL `app_name` field), e.g. "patroni", "haproxy", "pgbouncer", "fusebox", "kernel", "systemd", "sshd-session".}
      end

      argument :filter, :string do
        allow_nil? true

        description "Optional LogsQL fragment AND-ed in, e.g. `level:error`, `_msg:~\"timeout\"`, `error`."
      end

      argument :since, :string do
        allow_nil? true

        description ~s{Window to look back over (default "1h"): "30m", "6h", "3d" or an ISO8601 timestamp.}
      end

      argument :limit, :integer do
        allow_nil? true
        description "Max lines (default 100)."
      end

      argument :environment, :string do
        allow_nil? true

        description ~s{B-64: "test", "live" or "none". With `project`: that member of its test/live pair. Without: the app logs of every project in that environment (from the database, so syslog-only apps count too).}
      end

      run fn input, _context ->
        args = input.arguments

        {:ok,
         logs(
           project: args[:project],
           server: args[:server],
           unit: args[:unit],
           filter: args[:filter],
           since: args[:since],
           limit: args[:limit] || 100,
           environment: args[:environment]
         )}
      end
    end

    action :log_sources, :map do
      description ~s{What is logging, per host, from VictoriaLogs: for each fleet host the app projects (`service`) and host units (`app_name`) with their line counts in the window (default "1h"). Use it to discover the right `project` / `unit` for get_logs, and to spot a source that went silent. A host that cannot be queried is listed with its error.}

      argument :since, :string do
        allow_nil? true
        description ~s{Window (default "1h").}
      end

      run fn input, _context -> {:ok, log_sources(input.arguments[:since] || "1h")} end
    end

    action :cluster_status, :map do
      description "Postgres HA topology from Patroni (the answer to 'who is the leader, is any replica lagging, is server3 still nofailover'). Per member: name, role (leader/replica), state (running/streaming/starting), host, timeline, lag, and the failover tags (nofailover/nosync/noloadbalance). Sourced from the Patroni REST /cluster API over WireGuard; degrades to a clear error if no member is reachable. Read-only."

      run fn _input, _context -> {:ok, cluster_status()} end
    end

    action :haproxy_backends, :map do
      description "HAProxy backend health per host (B-589) — the routing truth no other tool proves. Live `show stat` over each Fusebox node's runtime socket: per (server, backend, server-line) the status (UP/DOWN/MAINT/no check), weight, check_status, check latency, seconds since last change. Answers 'is this actually being served' — heartbeat health:ok is NOT the same as HAProxy-UP (the B-359 0-backends window). Returns {error, backends}. Read-only."

      run fn _input, _context -> {:ok, OpsCenter.HAProxyStatus.gather()} end
    end

    action :running_vms, :map do
      description "Raw Firecracker VM inventory from kernel truth (B-590) — every `firecracker --id <name>` process across the fleet, NOT filtered to registered projects. Unlike list_vms (heartbeat-derived), this surfaces adopted-but-unregistered VMs (e.g. the chat-service XMPP bus) and mid-swap VMs not yet heartbeating. Per VM: server, vm_name, pid, image, ip, matched project (or nil), registered, heartbeating. Sourced from /proc (§1.4), not the VMRegistry cache. Returns {error, vms}. Read-only."

      run fn _input, _context -> {:ok, OpsCenter.RunningVms.gather()} end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # B-4846: host-level truth (host logs, HAProxy, raw VM inventory, Patroni,
    # what is logging where) is for fleet operators only.
    policy action([:haproxy_backends, :running_vms, :log_sources, :cluster_status]) do
      access_type :strict
      authorize_if FleetOperator
    end

    # B-4846: per-project reports. A non-operator must name a project it can
    # access; the cross-project form (no project) is for fleet operators.
    policy action([:step_timing_stats, :change_failure_rate]) do
      access_type :strict
      authorize_if FleetOperator
      authorize_if OpsCenter.Access.Checks.ProjectArgAccess
    end

    # B-4846: app logs carry tenant data; a non-operator reads only a member
    # project's, with a filter that cannot widen the query.
    policy action([:logs, :vm_logs]) do
      access_type :strict
      authorize_if FleetOperator
      authorize_if OpsCenter.Access.Checks.ProjectLogAccess
    end

    # --- live VM set (heartbeat truth) ---------------------------------------
  end

  # B-4846: an authorized call sees only the actor's projects (a fleet operator
  # sees all); an internal `authorize?: false` call is a system read.
  defp scope(rows, %{authorize?: false}), do: rows
  defp scope(rows, context), do: Access.scope_rows(rows, context.actor)

  defp live_vms do
    """
    SELECT p.slug, srv.name, rs.vm_name,
           substring(rs.observed_version for 12), rs.health::text, rs.observed_ip,
           rs.last_heartbeat_at, rs.app_last_heartbeat_at,
           rs.app_probe_status, rs.app_probe_at
    FROM replica_states rs
    JOIN projects p ON p.id = rs.project_id
    JOIN servers srv ON srv.id = rs.server_id
    ORDER BY p.slug, srv.name
    """
    |> Repo.query!()
    |> Map.get(:rows)
    |> Enum.map(fn [slug, server, vm, ver, health, ip, hb, app_hb, probe, probe_at] ->
      %{
        "project" => slug,
        "server" => server,
        "vm_name" => vm,
        "version" => ver,
        "health" => health,
        "ip" => ip,
        "last_heartbeat_at" => ts(hb),
        "app_last_heartbeat_at" => ts(app_hb),
        # B-982: the two liveness clocks side by side. This pairing is the whole
        # diagnosis — `app_last_heartbeat_at` stale while `app_probe_status` is
        # "ok" means the app is serving and its REPORTING PATH is broken, which
        # on 2026-08-07 was indistinguishable from six dead applications.
        "app_probe_status" => probe,
        "app_probe_at" => ts(probe_at)
      }
    end)
  end

  # Rows are scoped to the actor afterwards (`scope/2`), as the SQL is.
  defp pending_by_slug do
    pending = OpsCenter.PendingUpdates.load(authorize?: false)

    Project
    |> Ash.read!(authorize?: false)
    |> Map.new(&{&1.slug, Map.get(pending, &1.id)})
  end

  defp pending_label(pending, slug) do
    case Map.get(pending, slug) do
      %{label: label} -> label
      _ -> nil
    end
  end

  defp deploy_status do
    pending = pending_by_slug()

    # B-720: the desired side of every row is the replica's EFFECTIVE intent —
    # its own Placement's pin when one exists (B-396), else the project-wide
    # ProjectIntent. Comparing raw pi.desired_version reported every pinned
    # placement (ingest/build advancing on their own pin) as diverged from a
    # version the operator deliberately froze. Mirrors Placements.version/4:
    #   desired = pl.desired_version || pi.desired_version
    #   pinned  = pl.version_pinned when a placement matched, else pi's
    # (both pin columns are NOT NULL, so the COALESCEs are exact).
    """
    SELECT p.slug, srv.name, rs.placement_name,
           substring(COALESCE(pl.desired_version, pi.desired_version) for 12),
           substring(rs.observed_version for 12),
           pi.paused, COALESCE(pl.version_pinned, pi.version_pinned),
           rs.health::text, rs.last_heartbeat_at,
           rs.app_last_heartbeat_at, rs.app_probe_status, rs.app_probe_at
    FROM project_intents pi
    JOIN projects p ON p.id = pi.project_id
    LEFT JOIN replica_states rs ON rs.project_id = pi.project_id
    LEFT JOIN servers srv ON srv.id = rs.server_id
    LEFT JOIN placements pl
           ON pl.project_id = pi.project_id
          AND pl.server_name = srv.name
          AND pl.name = rs.placement_name
    ORDER BY p.slug, srv.name, rs.placement_name
    """

    # --- desired vs observed (reconciler convergence) ------------------------

    |> Repo.query!()
    |> Map.get(:rows)
    |> Enum.map(fn [
                     slug,
                     server,
                     placement,
                     desired,
                     observed,
                     paused,
                     pinned,
                     health,
                     hb,
                     app_hb,
                     probe,
                     probe_at
                   ] ->
      %{
        # B-5112: what is on its way, so a converged row is not read as "done"
        # while a release waits or a hold lifts (nil when nothing is).
        "pending" => pending_label(pending, slug),
        "project" => slug,
        "server" => server,
        "placement_name" => placement,
        "desired_version" => desired,
        "observed_version" => observed,
        "converged" => not is_nil(desired) and desired == observed,
        "paused" => paused,
        "pinned" => pinned,
        "health" => health,
        "last_heartbeat_at" => ts(hb),
        # B-38: `health` is the VM process. These say whether the APP is reachable:
        # a converged, health-ok replica whose app never reported and whose host
        # probe reads no_ip served nothing for 10 minutes on 2026-12-23.
        "app_last_heartbeat_at" => ts(app_hb),
        "app_probe_status" => probe,
        "app_reachable" =>
          AppReachability.reachable(%{
            app_last_heartbeat_at: utc(app_hb),
            app_probe_status: probe,
            app_probe_at: utc(probe_at)
          })
      }
    end)
  end

  defp utc(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
  defp utc(other), do: other

  # --- build pipeline ------------------------------------------------------

  # B-803. The old predicate was `status IN ('queued','building','failed') OR
  # inserted_at > now() - interval '2 hours'` — the time bound applied only to
  # the right-hand side, so `failed` rows were returned FOREVER. Measured on
  # prod 2026-07-29: 70 failed rows going back to 2026-04-27, nothing prunes
  # build_queue, and each carried its full untruncated compile trace. Three
  # consecutive calls while watching a deploy returned ~4k tokens each, ~90% of
  # it months-old failures — and because LIMIT is applied after the OR, that
  # permanent history steadily crowds out the day's real builds.
  #
  # In-flight (queued/building) is still unbounded by time, deliberately: a
  # `building` row from six hours ago is a stuck build and hiding it would be
  # the more dangerous silence.
  @error_preview_bytes 400

  defp active_builds(since) do
    case parse_since(since) do
      {:ok, seconds} ->
        {:ok, recent_builds(seconds)}

      :error ->
        {:error, "could not parse since=#{inspect(since)} — use a duration like \"30m\", \"24h\", \"7d\" or \"2w\""}
    end
  end

  defp recent_builds(seconds) do
    """
    SELECT p.slug, substring(bq.source_ref for 12), bq.status::text,
           substring(coalesce(bq.artifact_hash, '') for 12),
           left(bq.error_message, #{@error_preview_bytes}),
           coalesce(length(bq.error_message), 0), bq.inserted_at
    FROM build_queue bq
    JOIN projects p ON p.id = bq.project_id
    WHERE bq.status IN ('queued', 'building')
       OR bq.inserted_at > now() - ($1 || ' seconds')::interval
    ORDER BY bq.inserted_at DESC
    LIMIT 30
    """
    |> Repo.query!([to_string(seconds)])
    |> Map.get(:rows)
    |> Enum.map(fn [slug, ref, status, artifact, err, err_len, at] ->
      %{
        "project" => slug,
        "source_ref" => ref,
        "status" => status,
        "artifact_hash" => nilify(artifact),
        "error" => err,
        # Say what was dropped rather than silently handing back a clipped
        # trace that looks complete.
        "error_truncated_bytes" => max(err_len - @error_preview_bytes, 0),
        "at" => ts(at)
      }
    end)
  end

  @since_units %{"m" => 60, "h" => 3_600, "d" => 86_400, "w" => 604_800}
  @default_since_seconds 86_400

  defp parse_since(nil), do: {:ok, @default_since_seconds}
  defp parse_since(""), do: {:ok, @default_since_seconds}

  defp parse_since(since) when is_binary(since) do
    with %{"n" => n, "unit" => unit} <-
           Regex.named_captures(~r/^\s*(?<n>\d+)\s*(?<unit>[mhdw])\s*$/i, since),
         {count, ""} <- Integer.parse(n),
         seconds when is_integer(seconds) <- @since_units[String.downcase(unit)] do
      {:ok, count * seconds}
    else
      _ -> :error
    end
  end

  defp parse_since(_), do: :error

  defp vm_logs(project, opts) do
    case resolve_log_environment(project, opts[:environment]) do
      {:ok, resolved} -> vm_logs_for(Keyword.get(resolved, :project, project), opts)
      {:error, message} -> message
    end
  end

  defp vm_logs_for(project, opts) do
    limit = Keyword.fetch!(opts, :limit)
    query = vm_logs_query(project, opts[:filter])
    query_opts = [limit: limit, start: opts[:since] || "1h"]

    case Client.query_cluster(query, query_opts) do
      {:ok, entries, errors} when entries != [] ->
        body =
          entries
          |> Enum.map_join("\n", fn e ->
            time = (e["_time"] || "") |> to_string() |> String.slice(0, 19)

            "#{time} [#{e["host"] || e["hostname"] || "?"}] #{e["level"] || ""} #{e["_msg"] || ""}"
          end)
          |> String.replace_invalid()

        body <> partial_coverage_note(errors)

      {:ok, [], errors} ->
        "No logs found in VictoriaLogs for `#{query}` (window #{query_opts[:start]}). " <>
          "Try a wider `since`, a looser `filter`, a different slug — or the project may not be shipping logs." <>
          partial_coverage_note(errors)

        # (the old `other ->` clause was unreachable: query_cluster/2 is spec'd to
        # only return {:ok, _, _} — Elixir 1.20's type system flags it)
    end
  end

  # B-317: a fan-out where some hosts failed must not read as a complete answer.
  #
  # `query_cluster/2` is deliberately partial-tolerant — one unreachable host
  # should not deny the logs the others hold. But every caller dropped the
  # `errors` element, so "no host answered" and "nothing matched" rendered
  # identically, and the empty-result text went on to blame the project
  # ("the project may not be shipping logs"). That is the sentence an agent
  # investigating server6/server7 was handed while the true cause was that the
  # remote endpoints pointed at an address nothing listened on (see
  # `EnvBuilder.maybe_put_remote_vlogs/2`) — it read as evidence of a shipping
  # gap and sent the investigation to the wrong subsystem.
  #
  # Naming the unreachable hosts turns a silent partial answer into a visible
  # one, which is also the "adding a host must not be a silent no-op"
  # requirement on the ticket.
  #
  # B-3238: but a source that ANSWERED with a 4xx did not fail to be reached —
  # VictoriaLogs rejected the query. An invalid LogsQL string is rejected by
  # every host at once, so the old wording turned one typo into "4 hosts
  # unreachable" (2026-11-29: a `| stats` pipe inside the AND-ed filter's
  # parentheses read as server6, server7 and both ops_center nodes being down).
  # A rejection is reported as a rejection, with VictoriaLogs' own reason.
  @doc false
  def partial_coverage_note([]), do: ""

  def partial_coverage_note(errors) do
    {rejected, unreachable} = Enum.split_with(errors, &query_rejected?/1)
    rejected_note(rejected) <> unreachable_note(unreachable)
  end

  @doc false
  def query_rejected?({_source, {:http, status, _body}}) when is_integer(status) and status in 400..499, do: true

  def query_rejected?(_), do: false

  defp rejected_note([]), do: ""

  # B-5113: refused for want of the select password, not for the query. The
  # insert-only frontend (:9428) answers select with 400 "select.disable"; the
  # store (:9429) answers a wrong password with 401.
  defp rejected_note([{_, {:http, status, body}} | _] = rejected)
       when status == 401 or (status == 400 and is_binary(body) and body != "") do
    if status == 401 or String.contains?(body, "select.disable") do
      select_auth_note(rejected, status)
    else
      query_rejected_note(rejected, status, body)
    end
  end

  defp rejected_note([{_, {:http, status, body}} | _] = rejected), do: query_rejected_note(rejected, status, body)

  defp select_auth_note(rejected, status) do
    sources = source_names(rejected)

    cause =
      if status == 401,
        do: "the log store rejected ops center's VICTORIALOGS_SELECT_PASSWORD (wrong or rotated)",
        else:
          "ops center has no VICTORIALOGS_SELECT_PASSWORD, so it asked the insert-only listener (:9428), which refuses reads"

    "\n\n⚠ LOGS UNREADABLE on #{length(sources)} source(s): " <>
      Enum.join(sources, ", ") <>
      ". The query is fine: #{cause}. Fix: run the `victorialogs` Ansible role, which hands the " <>
      "vault's select password to ops center (B-5113); the control plane restarts once to load it."
  end

  defp query_rejected_note(rejected, status, body) do
    sources = source_names(rejected)

    # --- VM/app logs from VictoriaLogs --------------------------------------

    reason =
      body |> to_string() |> String.replace_invalid() |> String.trim() |> String.slice(0, 300)

    "\n\n⚠ QUERY REJECTED by VictoriaLogs (HTTP #{status}) on #{length(sources)} source(s): " <>
      Enum.join(sources, ", ") <>
      ". Those hosts were reached — the LogsQL is invalid there: #{reason}. " <>
      "`filter` is AND-ed inside parentheses, so a pipe (`| stats`, `| extract`, `| uniq`) cannot go in it."
  end

  defp unreachable_note([]), do: ""

  defp unreachable_note(errors) do
    sources = source_names(errors)

    "\n\n⚠ PARTIAL RESULT — #{length(sources)} log source(s) unreachable: " <>
      Enum.join(sources, ", ") <>
      ". Logs held only by those hosts are MISSING from this answer; absence here is not evidence of absence."
  end

  defp source_names(errors), do: errors |> Enum.map(fn {source, _reason} -> to_string(source) end) |> Enum.sort()

  @doc """
  The LogsQL for get_vm_logs: the project's app lines (`project_match/1`),
  AND-ing in an optional caller-supplied filter (e.g. `level:error`).
  """
  @spec vm_logs_query(String.t(), String.t() | nil) :: String.t()
  def vm_logs_query(project, filter) do
    case filter |> to_string() |> String.trim() do
      "" -> project_logs_match(project)
      f -> "(#{project_logs_match(project)}) AND (#{f})"
    end
  end

  @doc """
  A project's app lines: `service` (BEAM apps, fusebox, console lines) OR the
  guest's own UDP syslog — VictoriaLogs files those under `app_name` (the tag)
  and `hostname` (the VM name, `<slug with hyphens>-<12 hex>`), with no
  `service`. The hostname check keeps a host unit that shares the project's
  name (the `fusebox` unit on `serverN`) out. Public for the mission page's
  LOGS panel (B-64), so both read the same lines.
  """
  @spec project_logs_match(String.t()) :: String.t()
  def project_logs_match(project) do
    p = escape(project)

    ~s|service:"#{p}" OR (app_name:"#{p}" AND hostname:~"#{quote_regex(guest_hostname_regex(project))}")|
  end

  defp guest_hostname_regex(project) do
    "^" <>
      (project |> String.trim() |> String.replace("_", "-") |> regex_escape()) <> "-[0-9a-f]{12}$"
  end

  defp regex_escape(s), do: String.replace(s, ~r/[.^$*+?()\[\]{}|\\]/, "\\\\\\0")

  # Inside a LogsQL quoted string a backslash and a quote need escaping.
  defp quote_regex(s), do: s |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))

  # A stats row from a guest's syslog: its hostname is the VM name of its tag.
  defp guest_syslog_row?(%{"app_name" => app, "hostname" => host})
       when is_binary(app) and app != "" and is_binary(host) do
    Regex.match?(Regex.compile!(guest_hostname_regex(app)), host)
  end

  defp guest_syslog_row?(_row), do: false

  @doc false
  def logs(opts) do
    case resolve_log_environment(opts[:project], opts[:environment]) do
      {:ok, resolved} -> logs_for(Keyword.merge(opts, resolved))
      {:error, message} -> message
    end
  end

  defp logs_for(opts) do
    limit = Keyword.fetch!(opts, :limit)
    since = opts[:since] || "1h"

    case build_logs_query(opts) do
      {:error, msg} ->
        msg

      {:ok, query} ->
        query_opts = [limit: limit, start: since]

        result =
          case opts[:server] do
            server when is_binary(server) and server != "" ->
              server = String.trim(server)

              if server in local_vl_servers() do
                case Client.query_server(server, scope_to_host(query, server), query_opts) do
                  {:ok, entries} -> {:ok, entries, []}
                  {:error, reason} -> {:ok, [], [{server, reason}]}
                end
              else
                # No VictoriaLogs of its own (a db_voter forwards its syslog to
                # a peer's): find its lines wherever they landed.
                Client.query_cluster(~s|(#{query}) AND hostname:"#{escape(server)}"|, query_opts)
              end

            _ ->
              Client.query_cluster(query, query_opts)
          end

        case result do
          {:ok, [], errors} ->
            "No logs in VictoriaLogs for `#{query}`#{server_note(opts[:server])} (window #{since}). " <>
              "Try a wider `since`, a looser `filter`, or list_log_sources to see what is logging." <>
              partial_coverage_note(errors)

          {:ok, entries, errors} ->
            entries
            |> Enum.sort_by(&(&1["_time"] || ""), :desc)
            |> Enum.take(limit)
            |> Enum.map_join("\n", &render_log_line/1)
            |> String.replace_invalid()
            |> Kernel.<>(partial_coverage_note(errors))

            # (the old `other ->` clause was unreachable: query_cluster/2 is spec'd
            # to only return {:ok, _, _} — Elixir 1.20's type system flags it)
        end
    end
  end

  @doc """
  B-1740 (pure): scope a query to ONE host's own logs inside that host's
  VictoriaLogs. Its instance also receives syslog FORWARDED from hosts without
  one (server3 → server4), so lines carrying another fleet host's `hostname`
  are excluded; app logs (no `hostname`) stay.
  """
  @spec scope_to_host(String.t(), String.t()) :: String.t()
  def scope_to_host("*", server), do: ~s|hostname:"#{escape(server)}" OR NOT hostname:~"^server[0-9]+$"|

  def scope_to_host(query, server),
    do: ~s|(#{query}) AND (hostname:"#{escape(server)}" OR NOT hostname:~"^server[0-9]+$")|

  defp local_vl_servers do
    case Server.names_with_capability("firecracker") do
      {:ok, names} -> MapSet.to_list(names)
      _ -> []
    end
  end

  defp server_note(s) when is_binary(s) and s != "", do: " on #{s}"
  defp server_note(_), do: ""

  @doc """
  B-1740 (pure): the LogsQL for a `logs/1` call. `project` → its app lines
  (`service`, or a guest's own syslog: `app_name` + VM-name `hostname`),
  `unit` → `app_name` (both quoted, so a slug is never parsed as LogsQL),
  `filter` AND-ed in parenthesised. `server` scopes WHICH instance is asked,
  not the query. `{:error, msg}` when nothing narrows it at all.
  """
  @spec build_logs_query(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def build_logs_query(opts) do
    parts =
      Enum.filter(
        [
          present(opts[:project]) && "(#{project_logs_match(opts[:project])})",
          projects_match(opts[:projects]),
          present(opts[:unit]) && ~s(app_name:"#{escape(opts[:unit])}"),
          present(opts[:filter]) && "(#{String.trim(opts[:filter])})"
        ],
        & &1
      )

    cond do
      parts != [] -> {:ok, Enum.join(parts, " AND ")}
      present(opts[:server]) -> {:ok, "*"}
      true -> {:error, "get_logs needs at least one of: project, server, unit, filter."}
    end
  end

  # B-64: an environment without a project — the OR of its projects' matches.
  # --- B-1740: general log query + sources ---------------------------------

  defp projects_match([_ | _] = slugs), do: "(" <> Enum.map_join(slugs, " OR ", &"(#{project_logs_match(&1)})") <> ")"

  defp projects_match(_), do: false

  @environments %{"test" => :test, "live" => :live, "none" => nil}

  @doc """
  B-64: resolve an `environment` argument (`test` | `live` | `none`, any
  case) against the database. With a project: `{:ok, [project: member]}`,
  that member of its test/live pair (`none`: the project itself, when it has
  no environment). Without one: `{:ok, [projects: slugs]}`, every project in
  that environment. No environment: unchanged. `{:error, message}` for an
  unknown value, a missing side or an empty environment.
  """
  @spec resolve_log_environment(String.t() | nil, String.t() | nil) ::
          {:ok, keyword()} | {:error, String.t()}
  def resolve_log_environment(project, environment) do
    env = environment |> to_string() |> String.trim() |> String.downcase()

    cond do
      env == "" and present(project) ->
        {:ok, [project: project]}

      env == "" ->
        {:ok, []}

      not Map.has_key?(@environments, env) ->
        {:error, ~s(environment must be test, live or none, not "#{env}".)}

      present(project) ->
        pair_member(String.trim(project), env)

      true ->
        environment_projects(env)
    end
  end

  defp pair_member(slug, env) do
    case OpsCenter.Environments.pair(slug) do
      {:error, :not_found} ->
        {:error, "no project #{inspect(slug)}."}

      {:ok, %{single: %{slug: s}}} when env == "none" ->
        {:ok, [project: s]}

      {:ok, %{single: %{}}} ->
        {:error, "#{slug} has no #{env} environment (it is not part of a test/live pair)."}

      {:ok, _pair} when env == "none" ->
        {:error, "#{slug} is a #{current_environment(slug)} project, not one without an environment."}

      {:ok, pair} ->
        case Map.get(pair, String.to_existing_atom(env)) do
          %{slug: member} -> {:ok, [project: member]}
          nil -> {:error, "#{slug} has no #{env} environment."}
        end
    end
  end

  defp current_environment(slug) do
    case OpsCenter.Environments.pair(slug) do
      {:ok, %{test: %{slug: ^slug}}} -> "test"
      _ -> "live"
    end
  end

  defp environment_projects(env) do
    wanted = Map.fetch!(@environments, env)

    slugs =
      Project
      |> Ash.Query.select([:slug, :environment])
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.environment == wanted))
      |> Enum.map(& &1.slug)
      |> Enum.sort()

    case slugs do
      [] -> {:error, "no project is in environment #{env}."}
      slugs -> {:ok, [projects: slugs]}
    end
  end

  defp present(v), do: is_binary(v) and String.trim(v) != ""
  defp escape(v), do: v |> String.trim() |> String.replace(~s("), ~s(\\"))

  @doc """
  B-1740 (pure): one line per entry. Host syslog carries `hostname` +
  `app_name` → `[server5 patroni]`; an app log carries `service` + `host`
  (the BEAM node) → `[coding_agent coding_agent_…@172.20.5.85]`.
  """
  @spec render_log_line(map()) :: String.t()
  def render_log_line(e) do
    time = (e["_time"] || "") |> to_string() |> String.slice(0, 19)

    source =
      case e do
        %{"hostname" => h} when is_binary(h) and h != "" -> "#{h} #{e["app_name"] || "?"}"
        _ -> "#{e["service"] || "?"} #{e["host"] || "?"}"
      end

    level = e["level"] || ""
    msg = (e["_msg"] || "") |> to_string() |> String.trim()
    "#{time} [#{source}] #{level} #{msg}"
  end

  @doc false
  def log_sources(since) do
    servers =
      case Server.names_with_capability("firecracker") do
        {:ok, names} -> Enum.sort(names)
        _ -> []
      end

    query = "_time:#{since} * | stats by (service, app_name, hostname) count() lines"

    servers
    |> Task.async_stream(
      fn s ->
        {s, Client.query_server(s, query, limit: 500, start: since)}
      end,
      timeout: 15_000,
      on_timeout: :kill_task
    )
    |> Enum.zip(servers)
    |> Map.new(fn
      {{:ok, {s, {:ok, rows}}}, _} -> {s, summarize_sources(rows)}
      {{:ok, {s, {:error, reason}}}, _} -> {s, %{"error" => inspect(reason)}}
      {{:exit, reason}, s} -> {s, %{"error" => inspect(reason)}}
    end)
    |> Map.put("window", since)
  end

  @doc """
  B-1740 (pure): stats rows `%{"service", "app_name", "hostname", "lines"}` →
  apps (by service) and host units (by app_name), each sorted by line count.
  A guest's UDP syslog row (`hostname` = the VM name of its `app_name`) counts
  as that project's app.
  """
  @spec summarize_sources([map()]) :: map()
  def summarize_sources(rows) do
    # A guest's own syslog lines (tag + VM-name hostname) are its app's lines.
    rows =
      Enum.map(rows, fn row ->
        if guest_syslog_row?(row),
          do: Map.merge(row, %{"service" => row["app_name"], "app_name" => ""}),
          else: row
      end)

    {units, apps} = Enum.split_with(rows, &present(&1["app_name"]))

    %{
      "apps" => tally(apps, "service"),
      "host_units" => tally(units, "app_name")
    }
  end

  defp tally(rows, field) do
    rows
    |> Enum.group_by(& &1[field], &to_int(&1["lines"]))
    |> Enum.map(fn {name, ns} -> %{"name" => name, "lines" => Enum.sum(ns)} end)
    |> Enum.reject(&(not present(&1["name"])))
    |> Enum.sort_by(& &1["lines"], :desc)
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_binary(n), do: String.to_integer(n)
  defp to_int(_), do: 0

  defp cluster_status do
    case Patroni.cluster() do
      {:ok, %{members: members, scope: scope, source: source} = view} ->
        # B-446: leader-truth + divergence surfaced. `divergent: true` means
        # members disagree about the cluster (stale raft view / partition) —
        # `views` then carries each endpoint's summary so the disagreement is
        # inspectable from the tool output itself.
        then(
          %{
            "scope" => scope,
            "source" => source,
            "members" => members,
            "leader_view" => Map.get(view, :leader_view),
            "divergent" => Map.get(view, :divergent)
          },
          fn m ->
            case Map.get(view, :views) do
              nil -> m
              views -> Map.put(m, "views", views)
            end
          end
        )

      {:error, :unreachable} ->
        %{
          "error" =>
            "no Patroni member reachable on :8008 over WireGuard (tried #{Enum.join(Patroni.endpoints(), ", ")})",
          "members" => []
        }
    end
  end

  defp ts(nil), do: nil
  defp ts(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp ts(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp ts(other), do: to_string(other)

  defp nilify(""), do: nil
  defp nilify(v), do: v

  # --- Patroni cluster (HA topology) --------------------------------------

  # --- helpers -------------------------------------------------------------
end

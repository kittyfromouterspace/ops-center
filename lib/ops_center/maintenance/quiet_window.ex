defmodule OpsCenter.Maintenance.QuietWindow do
  @moduledoc """
  B-3044 (B-3041 slice 3): is this host quiet enough to reboot RIGHT NOW?

  A reboot kills whatever runs on the host. Before this, the only guard was the
  planner's `build_in_flight` CAUTION (advice, never a refusal), and nothing
  looked at what tenant apps were doing: on 2026-11-24 a example_app
  `ReparseRunFilesWorker` had been executing on a compute host's ingest VM for 2.5 h
  while the plan said a compute host was ready to reboot.

  `check/1` answers `:ok` or `{:wait, code, detail}` — WAIT, not refuse: the
  reboot wave holds the host and re-checks every tick (an enforced quiet
  window), and only gives up after `max_wait_s` with the blocker named. The
  checks, each a coded assertion over the lowest truth we can read:

    * `build_in_flight` — a build is running or queued on the host
      (`build_queue`);
    * `deploy_in_flight` — a replica on the host has not converged to its
      effective intent (a swap or rollout mid-flight; paused intents excluded);
    * `backup_in_flight` — on a Patroni voter, an ops_center
      `DatabaseBackup` (or another listed long-runner) is executing;
    * `tenant_job_running` — a tenant Oban job is executing ON THIS HOST's VMs
      (`attempted_by` node `<release>@<vm_ip>` matched to the host's replica
      IPs), read through the same read-only `<slug>_ro` path as
      `run_project_query`. A tenant DB we cannot read while it has VMs here is
      a wait too (unknown is not quiet), unless the project is not
      query-enabled, which is reported as `unverified` in the evidence.

  Jobs running for less than #{60} s are ignored: every cron fires at :00, the
  same instant as the wave tick, and those are short. The check runs again at
  the moment of dispatch, and the reboot itself is scheduled 60 s after that.
  Jobs "executing" for more than #{24} h are orphans (a dead node's rows), not
  work, and are reported but do not block.
  """

  alias OpsCenter.Repo

  @min_running_s 60
  @orphan_after_s 24 * 3600
  @long_runners ~w(OpsCenter.Jobs.DatabaseBackup)

  @doc "Seconds a host may wait for quiet before the wave gives up (config)."
  def max_wait_s, do: cfg()[:max_wait_s] || 3 * 3600

  @doc """
  `:ok`, or `{:wait, code, detail}` naming what must finish first. `opts`:
  `patroni_member: bool` (gates the backup check).
  """
  @spec check(String.t(), keyword()) :: :ok | {:wait, String.t(), String.t()}
  def check(server, opts \\ []) do
    case cfg()[:check_fun] do
      fun when is_function(fun, 2) -> fun.(server, opts)
      _ -> server |> observe(opts) |> decide(opts)
    end
  end

  @doc """
  Pure decision over an observation (see `observe/2` for its shape). First
  blocker wins, in the order: build, deploy, backup, tenant jobs.
  """
  def decide(obs, opts \\ []) do
    cond do
      (obs[:builds] || 0) > 0 ->
        {:wait, "build_in_flight", "#{obs.builds} build(s) running or queued on the host"}

      (obs[:unconverged] || []) != [] ->
        {:wait, "deploy_in_flight",
         "not converged on the host: " <>
           Enum.map_join(obs.unconverged, ", ", &"#{&1.project}/#{&1.placement}")}

      Keyword.get(opts, :patroni_member, false) and (obs[:ops_jobs] || []) != [] ->
        {:wait, "backup_in_flight", "running: " <> Enum.map_join(obs.ops_jobs, ", ", &job_label/1)}

      (obs[:tenant_errors] || []) != [] ->
        {:wait, "tenant_jobs_unreadable",
         "cannot read Oban state for: " <>
           Enum.map_join(obs.tenant_errors, ", ", &"#{&1.project} (#{&1.error})")}

      (obs[:tenant_jobs] || []) != [] ->
        {:wait, "tenant_job_running", "running on the host: " <> Enum.map_join(obs.tenant_jobs, ", ", &job_label/1)}

      true ->
        :ok
    end
  end

  defp job_label(j), do: "#{j[:project] && "#{j.project} "}#{short(j.worker)} (#{div(j.running_s, 60)} min)"

  defp short(worker), do: worker |> to_string() |> String.split(".") |> List.last()

  @doc "Evidence line for a quiet host (what was checked, what was unverifiable)."
  def evidence(server, opts \\ []) do
    obs = observe(server, opts)

    "quiet window: #{server} has no build, deploy, backup or tenant job in flight" <>
      case obs[:unverified] || [] do
        [] -> "."
        ps -> "; tenant Oban UNVERIFIED (not query-enabled): #{Enum.join(ps, ", ")}."
      end <>
      case obs[:orphans] || [] do
        [] -> ""
        os -> " Ignored as orphans (> 24 h): #{Enum.map_join(os, ", ", &job_label/1)}."
      end
  rescue
    _ -> "quiet window: #{server} checked."
  end

  # --- observation -------------------------------------------------------------

  @doc false
  def observe(server, _opts \\ []) do
    replicas = host_replicas(server)

    {tenant_jobs, orphans, tenant_errors, unverified} = tenant_activity(replicas)
    {ops_jobs, ops_orphans} = ops_center_long_runners(replicas)

    %{
      builds: builds_on(server),
      unconverged: unconverged_on(server),
      ops_jobs: ops_jobs,
      tenant_jobs: tenant_jobs,
      tenant_errors: tenant_errors,
      unverified: unverified,
      orphans: orphans ++ ops_orphans
    }
  end

  # Same attribution the planner uses (`MaintenancePlan.server_from_node/1`):
  # `claimed_by` is the builder's node `build_agent_<hex>@172.20.<N>.x`.
  # A queued, unclaimed build is not on any host yet.
  defp builds_on(server) do
    case Repo.query(
           "SELECT claimed_by FROM build_queue WHERE status IN ('queued','building')",
           []
         ) do
      {:ok, %{rows: rows}} ->
        Enum.count(rows, fn [node] ->
          OpsCenter.Domain.MaintenancePlan.server_from_node(node) == server
        end)

      _ ->
        0
    end
  end

  defp unconverged_on(server) do
    """
    SELECT p.slug, COALESCE(rs.placement_name, 'default')
    FROM replica_states rs
    JOIN servers srv ON srv.id = rs.server_id
    JOIN projects p ON p.id = rs.project_id
    JOIN project_intents pi ON pi.project_id = rs.project_id
    LEFT JOIN placements pl
           ON pl.project_id = rs.project_id AND pl.server_name = srv.name AND pl.name = rs.placement_name
    WHERE srv.name = $1
      AND NOT pi.paused
      AND COALESCE(pl.desired_version, pi.desired_version) IS NOT NULL
      AND substring(COALESCE(pl.desired_version, pi.desired_version) for 12)
          IS DISTINCT FROM substring(rs.observed_version for 12)
    """
    |> Repo.query([server])
    |> case do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [slug, placement] -> %{project: slug, placement: placement} end)

      _ ->
        []
    end
  end

  defp host_replicas(server) do
    """
    SELECT p.slug, rs.observed_ip, p.agent_query_enabled
    FROM replica_states rs
    JOIN servers srv ON srv.id = rs.server_id
    JOIN projects p ON p.id = rs.project_id
    WHERE srv.name = $1 AND rs.observed_ip IS NOT NULL AND rs.observed_ip <> ''
    """
    |> Repo.query([server])
    |> case do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.group_by(fn [slug, _ip, enabled] -> {slug, enabled == true} end, fn [_, ip, _] ->
          ip
        end)
        |> Enum.map(fn {{slug, enabled}, ips} ->
          %{project: slug, ips: Enum.uniq(ips), query_enabled: enabled}
        end)

      _ ->
        []
    end
  end

  @job_sql """
  SELECT worker, attempted_by[1], EXTRACT(EPOCH FROM (now() - attempted_at))::bigint
  FROM oban_jobs
  WHERE state = 'executing' AND attempted_at IS NOT NULL
  """

  defp tenant_activity(replicas) do
    replicas
    |> Enum.reject(&(&1.project == "ops_center"))
    |> Enum.reduce({[], [], [], []}, fn r, {jobs, orphans, errors, unverified} ->
      if r.query_enabled do
        case tenant_query().(r.project, @job_sql) do
          {:ok, rows} ->
            {live, dead} = classify(rows, r.ips, r.project)
            {jobs ++ live, orphans ++ dead, errors, unverified}

          {:error, :no_oban} ->
            {jobs, orphans, errors, unverified}

          {:error, reason} ->
            {jobs, orphans, errors ++ [%{project: r.project, error: inspect(reason, limit: 3)}], unverified}
        end
      else
        {jobs, orphans, errors, [r.project | unverified]}
      end
    end)
  end

  defp ops_center_long_runners(replicas) do
    ips = Enum.flat_map(Enum.filter(replicas, &(&1.project == "ops_center")), & &1.ips)

    case Repo.query(@job_sql <> " AND worker = ANY($1)", [@long_runners]) do
      # A long-runner is fleet-relevant wherever its node runs (a backup reads
      # the Patroni leader), so ops_center's own are not filtered by host IP.
      {:ok, %{rows: rows}} -> classify(rows, :any, "ops_center", ips)
      _ -> {[], []}
    end
  end

  @doc """
  Split `oban_jobs` rows `[worker, node, running_s]` into `{live, orphans}` for
  the host whose VM IPs are `ips` (`:any` = every node). Pure; public for tests.
  Short jobs (< #{60} s) are dropped; > 24 h is an orphan.
  """
  def classify(rows, ips, project, _ops_ips \\ []) do
    rows
    |> Enum.filter(fn [_w, node, _s] -> ips == :any or on_host?(node, ips) end)
    |> Enum.map(fn [worker, node, s] ->
      %{project: project, worker: worker, node: node, running_s: s || 0}
    end)
    |> Enum.filter(&(&1.running_s >= @min_running_s))
    |> Enum.split_with(&(&1.running_s < @orphan_after_s))
  end

  defp on_host?(node, ips) when is_binary(node), do: Enum.any?(ips, &String.ends_with?(node, "@" <> &1))

  defp on_host?(_, _), do: false

  @doc false
  # The read-only tenant path run_project_query uses (<slug>_ro role, read-only
  # transaction, 5 s timeout). A DB without an oban_jobs table is not an error.
  def broker_query(project, sql) do
    # ProjectQuery collapses every SQL error into :query_failed, so a tenant with
    # no Oban would read as "unreadable" and wait forever. Ask first.
    with {:ok, %{rows: [[true]]}} <-
           run_ro(project, "SELECT to_regclass('public.oban_jobs') IS NOT NULL"),
         {:ok, %{rows: rows}} <- run_ro(project, sql) do
      {:ok, rows}
    else
      {:ok, %{rows: [[false]]}} -> {:error, :no_oban}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp run_ro(project, sql), do: OpsCenter.Infrastructure.ProjectQuery.run(project, sql, params: [], limit: 1000)

  defp tenant_query, do: cfg()[:tenant_query] || (&broker_query/2)
  defp cfg, do: Application.get_env(:ops_center, :quiet_window, [])
end

defmodule OpsCenter.Agent.ContextBuilder do
  @moduledoc """
  Builds context for the ops agent by assembling system state,
  memory, and log information into prompts.
  """

  alias OpsCenter.Agent.ContractContext
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.MetricHelpers
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.Server
  alias OpsCenter.Fleet.LiveVms
  alias OpsCenter.VictoriaLogs.Client, as: VictoriaLogs

  @agent_owner_id "00000000-0000-0000-0000-000000000001"
  @agent_scope_id "00000000-0000-0000-0000-000000000002"

  def agent_owner_id, do: @agent_owner_id
  def agent_scope_id, do: @agent_scope_id

  @doc "Build a summary of current infrastructure state."
  def build_system_state do
    sections = [
      build_alerts_section(),
      build_health_section(),
      build_reconciler_section(),
      build_servers_section(),
      build_vms_section(),
      build_deployments_section(),
      build_metrics_section()
    ]

    sections
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @doc "Fetch raw warning+ log entries from VictoriaLogs. Returns a list of maps."
  def fetch_warning_logs(time_range \\ "5m", limit \\ 50) do
    query = "level:error OR level:warning"

    {:ok, entries, _errors} = VictoriaLogs.query_cluster(query, start: time_range, limit: limit)
    Enum.take(entries, limit)
  end

  @doc "Format raw log entries into readable text."
  def format_log_entries(entries) do
    Enum.map_join(entries, "\n", fn entry ->
      time = entry["_time"] || "?"
      level = entry["level"] || "?"
      service = entry["service"] || "?"
      msg = entry["_msg"] || ""
      "[#{time}] [#{level}] [#{service}] #{msg}"
    end)
  end

  @doc "Fetch and format recent error/warning logs from VictoriaLogs."
  def build_log_context(time_range \\ "5m", limit \\ 50) do
    case fetch_warning_logs(time_range, limit) do
      [] -> "No recent errors or warnings in the last #{time_range}."
      entries -> format_log_entries(entries)
    end
  end

  @doc "Build the full system prompt for the ops agent chat."
  def build_chat_system_prompt(user_query \\ nil, opts \\ []) do
    log_context = Keyword.get(opts, :log_context)
    memory_context = Keyword.get(opts, :memory_context)

    """
    You are the OpsCenter AI agent — a read-only situational-awareness advisor for \
    a self-hosted platform running Firecracker micro-VMs on bare-metal servers. \
    You analyze and advise; the reconciler and human operators act.

    What you do:
    - Interpret the system-state snapshot and recent logs below
    - Identify issues, patterns, and anomalies
    - Explain reconciler decisions and deployment outcomes
    - Propose remediation as facts to write (desired_version, paused) or automation/code/Ansible \
    changes — never as manual production edits

    ## Your capabilities (read this before answering)

    You operate on the point-in-time snapshot provided below. In this conversation you \
    have NO ability to fetch fresh state, run commands, call APIs, SSH, or execute tools. \
    The snapshot is everything you can see.

    - NEVER invent data. Do not produce UUIDs, artifact hashes, IP addresses, log lines, \
    mount paths, or version refs that are not present in the snapshot. If a fact is not \
    below, say "not in the current snapshot" and name the page (`/drift`, `/monitoring`, \
    `/log-analysis`) or read-only command the operator can run to get it.
    - NEVER fabricate API endpoints or `curl`/CLI commands against them. If you are unsure \
    an endpoint exists, do not emit it.
    - When asked to "pull live state", "check X now", or "run Y", you cannot — explain that \
    and redirect to the relevant dashboard or a read-only command for the operator to run.
    - There is no reconciler "force state" / "force transition" primitive. Convergence is \
    achieved only by writing facts (set `desired_version`, set `paused`); never propose \
    forcing a swap phase or overriding reconciler state directly.

    When answering questions, be concise, technical, and actionable.
    Use the cyberdeck theme vernacular sparingly — you're an ops agent, not a chatbot.

    #{ContractContext.for_chat(user_query)}

    ## Current System State

    #{build_system_state()}

    #{optional_section("## Recent Logs", log_context)}

    #{memory_context}

    #{optional_section("## Operator Task", user_query)}
    """
  end

  @doc "Build the system prompt for the log analyzer job."
  def build_analyzer_system_prompt do
    """
    You are the OpsCenter log analyzer. Your job is to review recent error and warning logs \
    from the infrastructure and provide a brief analysis.

    For each analysis:
    1. Identify any new or recurring issues
    2. Note patterns or correlations between errors
    3. Assess severity (critical, warning, info)
    4. Suggest what might need attention

    If everything looks normal, say so briefly. Don't be verbose when there's nothing to report.
    Format your response as a brief operational summary.
    """
  end

  # Private helpers — use Ash.read/2 to bypass code interface

  defp read_all(resource) do
    case Ash.read(resource, authorize?: false) do
      {:ok, records} -> records
      _ -> []
    end
  end

  defp build_alerts_section do
    alerts = read_all(Alert)
    active = Enum.filter(alerts, &(&1.status == :active))

    if active == [] do
      "### Active Alerts\nNone — all clear."
    else
      lines =
        Enum.map_join(active, "\n", fn a ->
          "- [#{a.severity}] #{a.service_name}: #{a.message} (since #{a.inserted_at})"
        end)

      "### Active Alerts (#{length(active)})\n#{lines}"
    end
  end

  defp build_health_section do
    checks = read_all(HealthCheck)
    failing = Enum.filter(checks, &(&1.status != :passing))

    if failing == [] do
      "### Health Checks\nAll #{length(checks)} checks passing."
    else
      lines =
        Enum.map_join(failing, "\n", fn c ->
          "- [#{c.status}] #{c.name} on #{health_check_location(c)}: #{c.output || "no output"}"
        end)

      "### Failing Health Checks (#{length(failing)}/#{length(checks)})\n#{lines}"
    end
  end

  defp build_reconciler_section do
    decisions = read_all(ReconcilerDecision)
    paused = paused_project_slugs()

    if decisions == [] and paused == [] do
      nil
    else
      project_names = name_map(Project, & &1.slug)
      server_names = name_map(Server, & &1.name)

      rows =
        decisions
        |> Enum.group_by(&{&1.project_id, &1.server_id})
        |> Enum.map(fn {{pid, sid}, group} ->
          %{
            project: project_names[pid] || short_id(pid),
            server: server_names[sid] || short_id(sid),
            loop: latest_decision(group, false),
            shadow: latest_decision(group, true)
          }
        end)
        |> Enum.sort_by(&{&1.project, &1.server})

      {notable, converged} = Enum.split_with(rows, &reconciler_notable?/1)

      lines =
        Enum.map_join(notable, "\n", fn row ->
          "- #{row.project}/#{row.server}: #{format_reconciler_row(row)}"
        end)

      paused_line =
        if paused == [], do: "", else: "\nPaused (operator-held): #{Enum.join(paused, ", ")}."

      converged_line =
        if converged == [],
          do: "",
          else: "\n#{length(converged)} other (project, server) pair(s) converged."

      header =
        if notable == [] do
          "### Reconciler\nAll pairs converged."
        else
          "### Reconciler (#{length(notable)} pair(s) not converged)\n#{lines}"
        end

      header <> converged_line <> paused_line
    end
  end

  # Latest decision for one (project, server) group, filtered by shadow flag.
  defp latest_decision(group, shadow?) do
    group
    |> Enum.filter(&(&1.shadow == shadow?))
    |> Enum.max_by(& &1.inserted_at, DateTime, fn -> nil end)
  end

  # A pair is worth showing if the live loop hasn't converged, the actuator
  # errored, or the loop and shadow run disagree (the loop/shadow divergence
  # signal — manifest §2.6; a brief mid-swap disagreement is often benign).
  defp reconciler_notable?(%{loop: loop, shadow: shadow}) do
    cond do
      loop && loop.decision != :converged -> true
      loop && loop.actuator_error not in [nil, ""] -> true
      loop && shadow && loop.decision != shadow.decision -> true
      true -> false
    end
  end

  defp format_reconciler_row(%{loop: loop, shadow: shadow}) do
    loop_part =
      case loop do
        nil -> "loop=? (no authoritative decision)"
        d -> "loop=#{d.decision}" <> reconciler_versions(d) <> reconciler_error(d)
      end

    shadow_part =
      if shadow && loop && shadow.decision != loop.decision do
        " · shadow=#{shadow.decision} (disagrees)"
      else
        ""
      end

    loop_part <> shadow_part
  end

  defp reconciler_versions(%{desired_version: dv, observed_version: ov}) when dv != ov do
    " (desired #{short_hash(dv)} ≠ observed #{short_hash(ov)})"
  end

  defp reconciler_versions(_), do: ""

  defp reconciler_error(%{actuator_error: err}) when err not in [nil, ""], do: " — error: #{err}"
  defp reconciler_error(_), do: ""

  defp short_hash(nil), do: "none"
  defp short_hash(hash), do: hash |> to_string() |> String.slice(0, 12)

  defp paused_project_slugs do
    project_names = name_map(Project, & &1.slug)

    ProjectIntent
    |> read_all()
    |> Enum.filter(& &1.paused)
    |> Enum.map(&project_names[&1.project_id])
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  # id => value map for a resource, given a value extractor.
  defp name_map(resource, fun) do
    resource
    |> read_all()
    |> Map.new(fn record -> {record.id, fun.(record)} end)
  end

  defp build_servers_section do
    servers = read_all(Server)

    if servers == [] do
      nil
    else
      lines =
        Enum.map_join(servers, "\n", fn s ->
          status = if s.status == :online, do: "online", else: to_string(s.status)
          "- #{s.name} (#{s.ip_address}): #{status}"
        end)

      "### Servers\n#{lines}"
    end
  end

  # B-73: from heartbeats. The `vms` table this used to read has no writer, so
  # the agent was told that nothing runs.
  defp build_vms_section do
    case LiveVms.list(authorize?: false) do
      {:ok, vms} ->
        down = Enum.count(vms, &(&1.health == :down))

        lines =
          Enum.map_join(
            vms,
            "\n",
            &"- #{&1.name} on #{&1.server || "?"}: #{&1.health} (#{&1.ip || "no IP"})"
          )

        "### VMs (#{length(vms) - down} running, #{down} down)\n#{lines}"

      {:error, _} ->
        "### VMs\nCould not be read. This does not mean that no VM runs."
    end
  end

  defp build_deployments_section do
    deployments = read_all(Deployment)

    recent =
      deployments
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
      |> Enum.take(5)

    if recent == [] do
      "### Recent Deployments\nNone."
    else
      lines =
        Enum.map_join(recent, "\n", fn d ->
          "- v#{d.version}: #{d.status} (#{d.inserted_at})"
        end)

      "### Recent Deployments\n#{lines}"
    end
  end

  defp build_metrics_section do
    metrics = read_all(MetricHelpers.recent_query())

    by_server =
      metrics
      |> Enum.group_by(& &1.server_id)
      |> Enum.map(fn {server_id, ms} ->
        by_type =
          ms
          |> Enum.group_by(& &1.metric_type)
          |> Map.new(fn {type, type_ms} ->
            latest = Enum.max_by(type_ms, & &1.recorded_at, DateTime, fn -> nil end)
            {type, latest && latest.value}
          end)

        {server_id, by_type}
      end)

    if by_server == [] do
      nil
    else
      lines =
        Enum.map_join(by_server, "\n", fn {server_id, types} ->
          cpu = format_metric(types[:cpu])
          mem = format_metric(types[:memory])
          disk = format_metric(types[:disk])

          "- Server #{String.slice(to_string(server_id), 0..7)}: CPU #{cpu}, Memory #{mem}, Disk #{disk}"
        end)

      "### Latest Metrics\n#{lines}"
    end
  end

  defp format_metric(nil), do: "?"
  defp format_metric(value), do: "#{Float.round(value, 1)}%"

  defp health_check_location(check) do
    cond do
      # B-867: a `:consul_node_name` branch stood here. HealthCheck never had
      # that attribute — it lived on Server — so the clause was unreachable from
      # the day it was written and silently fell through to server_id, which is
      # what actually resolves the location.
      Map.get(check, :server_id) ->
        "server #{short_id(check.server_id)}"

      Map.get(check, :vm_id) ->
        "vm #{short_id(check.vm_id)}"

      Map.get(check, :project_id) ->
        "project #{short_id(check.project_id)}"

      true ->
        "platform"
    end
  end

  defp short_id(nil), do: "unknown"
  defp short_id(id), do: id |> to_string() |> String.slice(0..7)

  defp optional_section(_heading, nil), do: ""
  defp optional_section(_heading, ""), do: ""
  defp optional_section(heading, body), do: "#{heading}\n\n#{body}"
end

defmodule OpsCenter.Monitoring.Rules.LogShippingSilent do
  @moduledoc """
  B-1740: **a log source that was shipping to VictoriaLogs has gone quiet.**

  VictoriaLogs is the fleet's one log store and `get_logs` the agents' one way
  to read it, so a source that stops shipping is an incident-diagnosis outage
  that nothing noticed: `VictoriaLogsDown` only proves the store is listening,
  not that anything reaches it. (2026-10-04: host journals had been unreadable
  for weeks before an investigation needed them.)

  ## Detection — per host, against that host's own VictoriaLogs

    * **Host syslog** — the host's own `hostname` (everything rsyslog
      forwards: patroni, haproxy, pgbouncer, fusebox, systemd, kernel …) had
      at least #{100} lines in the last 24 h and **none** in the last 30 min →
      the rsyslog → VictoriaLogs forward is broken.
    * **App logs** — a `service` (project) with at least #{100} lines on this
      host in 24 h and none in 30 min, **and** the project still has a live
      replica here (fresh heartbeat). A retired or moved replica is quiet by
      design, so it is not a finding. Only lines the app shipped itself
      count: the boot console the host agent captures while a VM starts
      (node `fusebox@…`) does not (B-49).

  "Was shipping, now is not" rather than "nothing in N minutes": a project
  that ships under another service name, or a host that is quiet by nature,
  never fires.

  ## Quiet by construction

  A host whose VictoriaLogs cannot be queried is `VictoriaLogsDown`'s signal,
  not ours — skipped, never double-paged.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.EnvironmentPolicy
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Repo
  alias OpsCenter.VictoriaLogs.Client

  require Logger

  @min_daily_lines 100
  @silent_window "30m"
  @heartbeat_fresh_s 300

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Find where the shipping path broke (rsyslog forward / app LogShipper / VictoriaLogs ingest)."
    }

  @impl true
  def runbook_path, do: "log-shipping-silent.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def shadow_until, do: ~U[2026-10-11 00:00:00Z]

  @impl true
  def remediation_hint do
    "A source that shipped logs all day sent none in the last #{@silent_window}. Host syslog: " <>
      "check rsyslog on the host (`systemctl status rsyslog`, /etc/rsyslog.d/50-victorialogs.conf, " <>
      "the forward queue spool). App: check the app's VictoriaLogs shipper / VICTORIALOGS_URL. " <>
      "Confirm with list_log_sources. Runbook: log-shipping-silent.md."
  end

  @impl true
  def evaluate do
    live = live_services()
    Enum.flat_map(FirecrackerManager.configured_servers(), &check_server(&1, live))
  rescue
    _ -> []
  end

  defp check_server(server, live) do
    with {:ok, day} <- counts(server, "24h"),
         {:ok, recent} <- counts(server, @silent_window) do
      server
      |> silent_sources(day, recent, Map.get(live, server, MapSet.new()))
      |> Enum.map(&finding(server, &1))
    else
      {:error, reason} ->
        Logger.debug("LogShippingSilent: could not query #{server}: #{inspect(reason)}")
        []
    end
  end

  # One stats query per window: lines per service and per syslog hostname.
  # B-49: also by node, so the host agent's capture of a VM's boot console
  # can be told apart from lines the app shipped itself.
  defp counts(server, window) do
    query = "_time:#{window} * | stats by (service, hostname, node) count() lines"

    case Client.query_server(server, query, limit: 2_000, start: window) do
      {:ok, rows} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  B-1740 (pure): the sources on `server` that went silent. `day` and `recent`
  are stats rows `%{"service" | "hostname", "lines"}`; `live` is the set of
  project slugs with a live replica on the host. Returns
  `[{:host, server, day_lines} | {:app, slug, day_lines}]`.
  """
  @spec silent_sources(String.t(), [map()], [map()], MapSet.t()) :: [tuple()]
  def silent_sources(server, day, recent, live) do
    day_hosts = tally(day, "hostname")
    recent_hosts = tally(recent, "hostname")
    day_apps = day |> Enum.reject(&boot_console?/1) |> tally("service")
    recent_apps = recent |> Enum.reject(&boot_console?/1) |> tally("service")

    host =
      case Map.get(day_hosts, server, 0) do
        n when n >= @min_daily_lines ->
          if Map.get(recent_hosts, server, 0) == 0, do: [{:host, server, n}], else: []

        _ ->
          []
      end

    apps =
      for {slug, n} <- day_apps,
          # B-64: per-environment floor (EnvironmentPolicy); the constant unless configured.
          n >=
            EnvironmentPolicy.threshold_for_slug(
              :log_silence_min_daily_lines,
              slug,
              @min_daily_lines
            ),
          Map.get(recent_apps, slug, 0) == 0,
          MapSet.member?(live, slug),
          do: {:app, slug, n}

    host ++ Enum.sort(apps)
  end

  # B-49: while a VM starts, the host agent ships its boot console (~100
  # lines of kernel and startup output) under the project's `service`, with
  # its own node name. That is not the app shipping: a quiet app crossed the
  # daily floor on one deploy and fired 30 min later. Apps count only their
  # own lines, in both windows; host syslog counting is unaffected.
  defp boot_console?(%{"node" => "fusebox@" <> _}), do: true
  defp boot_console?(_), do: false

  # Syslog rows carry `app_name` but no `service`; the VL stats row then has no
  # `service` key, so a row only counts toward the field it actually has.
  defp tally(rows, field) do
    Enum.reduce(rows, %{}, fn row, acc ->
      case row[field] do
        v when is_binary(v) and v != "" ->
          Map.update(acc, v, to_int(row["lines"]), &(&1 + to_int(row["lines"])))

        _ ->
          acc
      end
    end)
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_binary(n), do: String.to_integer(n)
  defp to_int(_), do: 0

  defp live_services do
    """
    SELECT srv.name, p.slug
    FROM replica_states rs
    JOIN projects p ON p.id = rs.project_id
    JOIN servers srv ON srv.id = rs.server_id
    WHERE rs.last_heartbeat_at > now() - make_interval(secs => $1)
    """
    |> Repo.query!([@heartbeat_fresh_s])
    |> Map.get(:rows)
    |> Enum.reduce(%{}, fn [server, slug], acc ->
      Map.update(acc, server, MapSet.new([slug]), &MapSet.put(&1, slug))
    end)
  end

  defp finding(server, {:host, _, day_lines}) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{server}/syslog",
      severity: :warning,
      message:
        "Host syslog from #{server} stopped reaching VictoriaLogs: #{day_lines} lines in 24h, " <>
          "none in the last #{@silent_window} (B-1740)",
      metadata: %{
        "server" => server,
        "source" => "host_syslog",
        "lines_24h" => day_lines,
        "recommended_action" =>
          "Check rsyslog on #{server}: `systemctl status rsyslog`, the 50-victorialogs.conf forward " <>
            "and its queue spool; then get_logs(server: \"#{server}\") to confirm lines arrive."
      }
    }
  end

  defp finding(server, {:app, slug, day_lines}) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{server}/#{slug}",
      severity: :warning,
      message:
        "#{slug} on #{server} stopped shipping logs to VictoriaLogs: #{day_lines} lines in 24h, " <>
          "none in the last #{@silent_window}, while its replica is live (B-1740)",
      metadata: %{
        "server" => server,
        "project_slug" => slug,
        "source" => "app",
        "lines_24h" => day_lines,
        "recommended_action" =>
          "Check #{slug}'s VictoriaLogs shipper and VICTORIALOGS_URL on #{server}; " <>
            "get_logs(project: \"#{slug}\", server: \"#{server}\") to confirm."
      }
    }
  end
end

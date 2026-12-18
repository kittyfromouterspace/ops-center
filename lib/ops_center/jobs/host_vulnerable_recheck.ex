defmodule OpsCenter.Jobs.HostVulnerableRecheck do
  @moduledoc """
  Resolve `host_vulnerable` alerts as soon as the fix is INSTALLED — without
  waiting for the daily `HostPackageScan`.

  The full scan runs once a day (05:15) and is the only thing that resolved
  these alerts, so a package fixed at 06:57 stayed alerted for ~22 h. In that
  window the SRE sweep kept raising dry-run and apply cards for fixes already
  on disk and a human approved them: 2026-09-29, unattended-upgrades installed
  python3-jwt 2.10.1-4ubuntu1.1 on a compute host at 06:57, the pyjwt alerts on four
  hosts stayed active, and an approved apply at 10:10 changed 0 packages.

  This job is RESOLVE-ONLY and cheap: no advisory feed, just each affected
  host's current inventory (the same transports as `HostPackageScan`: fusebox
  RPC, or the reported host facts) against the fixed versions the alert
  already carries. Raising stays the daily scan's job.

  Fenced like the scan (B-1430): a host whose inventory cannot be read is
  UNKNOWN, not clean — its alerts are held. An alert resolves only when the
  package is present and its installed version is no longer older than EVERY
  fixed version on the alert. A removed package, or an alert without fixed
  versions, is left for the daily scan.

  Runs every 15 minutes, and shortly after every real `apply_host_updates`.
  """

  use Oban.Worker, queue: :default, max_attempts: 2, unique: [period: 60]

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.Server
  alias OpsCenter.Jobs.HostPackageScan
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Rules.HostVulnerable
  alias OpsCenter.Security.DebianVersion

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    alerts = dpkg_alerts()

    if alerts == [] do
      :ok
    else
      facts = HostPackageScan.host_facts_by_server()
      wanted = MapSet.new(alerts, &server_of/1)

      inventories =
        case Ash.read(Server, authorize?: false) do
          {:ok, servers} ->
            servers
            |> Enum.filter(&(MapSet.member?(wanted, &1.name) and HostPackageScan.scannable?(&1, facts)))
            |> Map.new(&{&1.name, HostPackageScan.inventory(&1, facts)})

          _ ->
            %{}
        end

      fixed = resolvable(alerts, inventories)

      Enum.each(fixed, fn key ->
        Logger.info("HostVulnerableRecheck: resolving host_vulnerable/#{key} — fix installed")
      end)

      Monitoring.resolve_scoped(HostVulnerable, fixed)
    end
  end

  @doc """
  The active dpkg alerts whose fix is now installed (pure). `inventories` maps
  a server name to `{:ok, %{packages: %{source_pkg => version}}}` or an error.
  """
  @spec resolvable([map()], %{optional(String.t()) => term()}) :: [String.t()]
  def resolvable(alerts, inventories) do
    alerts
    |> Enum.filter(fn alert ->
      with server when is_binary(server) <- server_of(alert),
           {:ok, %{packages: pkgs}} <- Map.get(inventories, server),
           package when is_binary(package) <- meta(alert, "package"),
           installed when is_binary(installed) <- Map.get(pkgs, package),
           [_ | _] = fixes <- fixed_versions(alert) do
        not Enum.any?(fixes, &DebianVersion.older?(installed, &1))
      else
        _ -> false
      end
    end)
    |> Enum.map(& &1.service_name)
  end

  defp fixed_versions(alert) do
    case meta(alert, "fixed_versions") do
      [_ | _] = list -> Enum.filter(list, &is_binary/1)
      _ -> alert |> meta("fixed_version") |> List.wrap() |> Enum.filter(&is_binary/1)
    end
  end

  # dpkg shape only: host/<server>/<package>@<version>. The pip shape
  # (host/<server>/pypi/...) has no fixed version to compare against.
  defp dpkg_alerts do
    case Alert.active(authorize?: false) do
      {:ok, alerts} ->
        Enum.filter(alerts, fn a ->
          a.alert_type == :host_vulnerable and
            match?(["host", _server, _rest], String.split(a.service_name, "/", parts: 3)) and
            not String.contains?(a.service_name, "/pypi/")
        end)

      _ ->
        []
    end
  end

  defp server_of(%{service_name: name}) do
    case String.split(name, "/", parts: 3) do
      ["host", server, _] -> server
      _ -> nil
    end
  end

  defp meta(%{metadata: m}, key) when is_map(m), do: Map.get(m, key)
  defp meta(_, _), do: nil
end

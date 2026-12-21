defmodule OpsCenter.LogAnalysis.Rules.NxdomainSpike do
  @moduledoc """
  Host-scoped DNS failure spike: "this host's resolver is broken" (B-5119).

  TransportErrorClass answers "what is failing, per service" (nxdomain at
  2 lines/15m per service). This rule answers the other question a DNS
  outage raises: are failures CONCENTRATED ON ONE HOST across services?
  When they are, the host's guest resolver (unbound on the bridge gateway,
  `infrastructure/roles/unbound`) or its upstream path is the suspect, not
  any one app.

  ## Detection

  - Counts deduped nxdomain/SERVFAIL lines per physical host in 15m.
    Host resolution: host-syslog copies carry the host's name; app
    copies carry `host: <node>@<vm_ip>`, whose /24 is the host's bridge
    subnet, mapped via ServerNetworkPool. Lines whose host cannot be
    resolved are skipped — TransportErrorClass still sees them per
    service.
  - Fires at 30 lines/host/15m (:warning), :critical at 200. Deliberately
    far above TransportErrorClass's per-service floor: this is the
    "resolver down" signal, not per-app noise.

  Every app line reaches VictoriaLogs twice (app shipper + host syslog),
  so entries are deduped on time + service + message first (B-2181).
  """

  use OpsCenter.LogAnalysis.Rule

  alias OpsCenter.Domain.ServerNetworkPool
  alias OpsCenter.LogAnalysis.Finding

  @warning_lines 30
  @critical_lines 200

  @impl true
  def rule_name, do: :nxdomain_spike

  @impl true
  def query do
    ~s{(level:error OR level:warning) AND (_msg:~"(?i)nxdomain|servfail")}
  end

  @impl true
  def time_range, do: "15m"

  @impl true
  def limit, do: 2000

  # Coverage: every server the pools know about, plus anything the entries
  # resolved to. A host whose failures STOPPED produces no lines — without
  # enumerating all hosts, its finding would never be covered and resolve.
  @impl true
  def scopes(entries), do: scopes(entries, [])

  @doc false
  def scopes(entries, opts) do
    smap = Keyword.get(opts, :server_map, subnet_server_map())
    names = Keyword.get(opts, :server_names, server_names())

    entry_keys =
      entries
      |> Enum.map(&host_key(&1, smap, names))
      |> Enum.reject(&match?({:unknown, _}, &1))
      |> Enum.map(fn {_kind, key} -> key end)

    Enum.uniq(Map.values(smap) ++ entry_keys)
  end

  @impl true
  def detect(entries), do: detect(entries, [])

  @doc false
  def detect(entries, opts) do
    smap = Keyword.get(opts, :server_map, subnet_server_map())
    names = Keyword.get(opts, :server_names, server_names())

    entries
    |> Enum.uniq_by(&{&1["_time"], &1["service"] || &1["app_name"], &1["_msg"]})
    |> Enum.flat_map(fn e ->
      case {host_key(e, smap, names), dns_class(e["_msg"])} do
        {{:unknown, _}, _} -> []
        {_, nil} -> []
        {key, class} -> [{key, class, e}]
      end
    end)
    |> Enum.group_by(fn {key, _, _} -> key end)
    |> Enum.flat_map(fn {{_kind, scope}, triples} ->
      count = length(triples)

      if count >= @warning_lines do
        classes = Enum.frequencies(Enum.map(triples, fn {_, c, _} -> c end))

        services =
          triples
          |> Enum.map(fn {_, _, e} -> service(e) end)
          |> Enum.uniq()
          |> Enum.sort()

        [
          %Finding{
            rule_name: :nxdomain_spike,
            scope_key: scope,
            severity: if(count >= @critical_lines, do: :critical, else: :warning),
            message:
              "#{scope}: #{count} DNS resolution failure(s) in 15m " <>
                "(nxdomain #{classes["nxdomain"] || 0}, servfail #{classes["servfail"] || 0}) " <>
                "across #{length(services)} service(s) — guest resolver suspect",
            evidence: triples |> Enum.take(10) |> Enum.map(fn {_, _, e} -> e end),
            metadata: %{
              "host" => scope,
              "count" => count,
              "nxdomain" => classes["nxdomain"] || 0,
              "servfail" => classes["servfail"] || 0,
              "services" => services,
              "window" => "15m"
            }
          }
        ]
      else
        []
      end
    end)
  end

  @impl true
  def remediation_for(finding) do
    %{
      owner: :gap,
      action: nil,
      note:
        "Guest DNS failures concentrated on #{finding.scope_key}: check " <>
          "unbound.service there (journalctl -u unbound; probe the bridge " <>
          "gateway from the host). unbound is agent-restartable via an " <>
          "approved proposal (max 2/h). See runbooks/nxdomain-spike.md."
    }
  end

  @impl true
  def runbook_path, do: "nxdomain-spike.md"

  @impl true
  def description,
    do: "Counts nxdomain/SERVFAIL lines per physical host — the 'this host's guest resolver is down' signal"

  # Host-syslog copies carry the server's name (B-2624); app copies carry
  # `host: "<node>@<vm_ip>"` or the bare VM IP via host syslog. The VM IP's
  # /24 is the host's bridge subnet (see subnet_server_map/0).
  defp host_key(entry, smap, names) do
    raw = entry["hostname"] || entry["host"] || entry["node"]

    cond do
      is_binary(raw) and (raw in names or raw in Map.values(smap)) ->
        {:server, raw}

      is_binary(raw) and raw != "" ->
        ip = raw |> String.split("@") |> List.last()

        case Map.get(smap, subnet(ip)) do
          nil -> {:ip, ip}
          name -> {:server, name}
        end

      true ->
        {:unknown, "unknown"}
    end
  end

  defp dns_class(msg) when is_binary(msg) do
    cond do
      Regex.match?(~r/nxdomain/i, msg) -> "nxdomain"
      Regex.match?(~r/servfail/i, msg) -> "servfail"
      true -> nil
    end
  end

  defp dns_class(_), do: nil

  defp service(entry), do: entry["service"] || entry["app_name"] || "unknown"

  defp subnet(ip) do
    ip |> String.split(".") |> Enum.take(3) |> Enum.join(".")
  end

  # /24 bridge subnet -> server name, from the IPAM pools (every pool row
  # for a server shares its bridge /24). Rescued to %{} — grouping degrades
  # to raw IPs — when the DB is unreachable, rather than crashing the scan.
  defp subnet_server_map do
    names = Map.new(servers(), &{&1.id, &1.name})

    [authorize?: false]
    |> ServerNetworkPool.list()
    |> result_list()
    |> Enum.reduce(%{}, fn pool, acc ->
      case {Map.get(names, pool.server_id), pool.base_ip} do
        {name, ip} when is_binary(name) and is_binary(ip) -> Map.put(acc, subnet(ip), name)
        _ -> acc
      end
    end)
  rescue
    _ -> %{}
  end

  # Server names, to recognise a host-syslog `hostname` as a host.
  defp server_names do
    servers() |> Enum.map(& &1.name) |> Enum.filter(&is_binary/1)
  rescue
    _ -> []
  end

  defp servers, do: [authorize?: false] |> OpsCenter.Domain.Server.list() |> result_list()

  defp result_list({:ok, rows}), do: rows
  defp result_list(rows) when is_list(rows), do: rows
  defp result_list(_), do: []
end

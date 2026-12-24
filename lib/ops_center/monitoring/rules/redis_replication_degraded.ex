defmodule OpsCenter.Monitoring.Rules.RedisReplicationDegraded do
  @moduledoc """
  B-31: **Redis has no master, two masters, or a master nobody follows.**

  Sentinel moves the master by itself, and a master without a good replica
  refuses writes (`min-replicas-to-write`). Both make a broken replica link
  an outage waiting to happen, and nothing else alerted on Redis replication.

  ## Detection

  `INFO replication` from every configured Redis host:

    * **no master (critical):** no reachable host is a master.
    * **two masters (critical):** more than one host claims to be master
      (a split; Sentinel normally demotes the stray one within seconds).
    * **no replica (warning):** the master has no connected replica.
    * **link down (warning):** a replica whose `master_link_status` is not up.
    * **unreadable (warning):** no host answered.

  A fleet with one configured host has no replication and produces nothing.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.RedisAdmin
  alias OpsCenter.Monitoring.Finding

  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Sentinel re-points instances; a stuck link needs a look."}

  @impl true
  def runbook_path, do: "sql-redis-failover.md"

  @impl true
  def slo_id, do: nil

  @impl true
  def route, do: :page

  @impl true
  def shadow_until, do: nil

  @impl true
  def remediation_hint do
    "Ask a Sentinel who the master is (runbook sql-redis-failover). A replica with its link down: " <>
      "`systemctl restart redis` there; the start wrapper re-points it at the master."
  end

  @impl true
  def evaluate do
    RedisAdmin.host_names()
    |> Map.new(&{&1, RedisAdmin.info(&1, "replication")})
    |> findings_for()
  end

  @doc false
  @spec findings_for(%{String.t() => {:ok, map()} | {:error, term()}}) :: [Finding.t()]
  def findings_for(infos) when map_size(infos) < 2, do: []

  def findings_for(infos) do
    readable = for {host, {:ok, info}} <- infos, into: %{}, do: {host, clean(info)}

    masters =
      readable
      |> Enum.filter(fn {_h, i} -> i["role"] == "master" end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    cond do
      readable == %{} ->
        [finding("redis-unreadable", :warning, "No Redis host answered INFO replication.", %{})]

      masters == [] ->
        [
          finding(
            "redis-master",
            :critical,
            "No Redis host is a master: queues and caches fail.",
            %{}
          )
        ]

      length(masters) > 1 ->
        [
          finding(
            "redis-two-masters",
            :critical,
            "More than one Redis master: #{Enum.join(masters, ", ")}.",
            %{"masters" => masters}
          )
        ]

      true ->
        [master] = masters
        replica_findings(master, readable[master]) ++ link_findings(readable)
    end
  end

  defp replica_findings(master, info) do
    if int(info["connected_slaves"]) == 0 do
      [
        finding(
          "redis-no-replica",
          :warning,
          "Redis master #{master} has no connected replica: it cannot fail over and refuses writes " <>
            "while min-replicas-to-write is unmet.",
          %{"master" => master}
        )
      ]
    else
      []
    end
  end

  defp link_findings(readable) do
    for {host, info} <- Enum.sort(readable),
        info["role"] == "slave",
        info["master_link_status"] != "up" do
      finding(
        "redis-link:#{host}",
        :warning,
        "Redis replica #{host} is not following its master (link #{info["master_link_status"] || "unknown"}).",
        %{"server" => host}
      )
    end
  end

  defp clean(info), do: Map.new(info, fn {k, v} -> {k, String.trim(to_string(v))} end)

  defp int(nil), do: 0

  defp int(v) do
    case Integer.parse(v) do
      {i, _} -> i
      :error -> 0
    end
  end

  defp finding(scope, severity, message, metadata) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: scope,
      severity: severity,
      message: message,
      metadata: metadata
    }
  end
end

defmodule OpsCenter.Maintenance.SqlRedisSwitchover do
  @moduledoc """
  B-47: what a reboot wave does about MySQL Group Replication and Redis
  Sentinel, as `PatroniSwitchover` does for PostgreSQL.

    * `fence/1`: before a reboot, and again right before the dispatch, the
      reboot must leave a majority: every configured MySQL member ONLINE, one
      Redis master with every replica linked, and a Sentinel quorum that can
      authorise a failover.
    * `switch/1`: after approval, immediately before the dispatch: when the
      host holds the MySQL primary, promote the ONLINE secondary with the
      highest weight above 0 (never the voter, whose weight is 0); when it runs
      the Redis master, ask a Sentinel on another host to fail over. Both are
      verified; anything short of that is an error and the wave aborts.
    * `rejoined?/1`: after the reboot the wave moves on only once every member
      is back: all MySQL members ONLINE, the Redis master with every replica.

  The control plane cannot reach the Sentinels or the database check service
  (mesh-only); every read and action goes through the host agent
  (`Fusebox.DbCheck`) on each host. A fleet with neither a group nor Sentinel
  passes every step untouched.

  The fence and the switch are deliberately conservative: a member that is
  already down blocks the wave instead of being rebooted around.
  """

  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.Infrastructure.MariaDBAdmin

  @verify_timeout_ms 30_000
  # --- the wave's entry points --------------------------------------------------
  @poll_ms 1_000
  @rpc_timeout_ms 75_000

  @type facts :: %{String.t() => {:ok, map()} | {:error, term()}}
  @type refusal :: {:refuse, String.t(), String.t()}

  @doc "`:ok` when rebooting `server` leaves both majorities intact."
  @spec fence(String.t()) :: :ok | refusal()
  def fence(server) do
    facts = facts_fun().()
    fence_decision(facts, group_fun().(), quorum_from(facts, server), 0)
  end

  @doc """
  Move the MySQL primary and the Redis master off `server`, verified.
  `{:ok, evidence}` (also when nothing had to move) or
  `{:error, code, detail}`.
  """
  @spec switch(String.t()) :: {:ok, String.t()} | {:error, String.t(), String.t()}
  def switch(server) do
    facts = facts_fun().()

    with {:ok, sql} <- switch_mysql(server, facts),
         {:ok, redis} <- switch_redis(server, facts_fun().()) do
      {:ok, Enum.join([sql, redis], "; ")}
    end
  end

  # --- pure decisions -------------------------------------------------------------

  @doc "After the reboot: `:ok` once every member is back, else `{:pending, detail}`."
  @spec rejoined?(String.t()) :: :ok | {:pending, String.t()}
  def rejoined?(server) do
    facts = facts_fun().()

    case rejoin_decision(facts, redis_expected(quorum_from(facts, server))) do
      :ok -> :ok
      {:pending, _} = pending -> pending
    end
  end

  @doc """
  The fence over every host's facts. `group?` says whether a MySQL group is
  known to exist even if no host reports it; `quorum` is a Sentinel's answer;
  `floor` a minimum member count (the configured counts reported by the hosts
  win when larger).
  """
  @spec fence_decision(facts(), boolean(), {:ok, map()} | {:error, term()}, non_neg_integer()) ::
          :ok | refusal()
  def fence_decision(facts, group?, quorum, floor) do
    mysql = reporters(facts, "mysql")
    redis = reporters(facts, "redis")

    with :ok <- mysql_readable(facts, mysql, group?),
         :ok <- agents_current(facts, group? or redis != []),
         :ok <- mysql_whole(mysql, floor, "mysql_majority_at_risk"),
         :ok <- redis_whole(redis, max(floor, redis_expected(quorum)), :fence) do
      sentinel_quorum(redis, quorum)
    end
  end

  @doc "The member to promote when `server` holds the MySQL primary."
  @spec mysql_candidate(String.t(), facts()) :: {:ok, String.t()} | refusal()
  def mysql_candidate(server, facts) do
    facts
    |> reporters("mysql")
    |> Enum.filter(fn {name, m} ->
      name != server and m["member_state"] == "ONLINE" and m["member_role"] == "SECONDARY" and
        weight(m) > 0
    end)
    |> Enum.sort_by(fn {name, m} -> {-weight(m), name} end)
    |> case do
      # --- MySQL -----------------------------------------------------------------------
      [{name, _} | _] ->
        {:ok, name}

      [] ->
        {:refuse, "no_mysql_candidate",
         "no ONLINE secondary with member weight above 0 besides #{server} (the voter never leads)"}
    end
  end

  @doc "Whether every member is back (`redis_floor`: expected Redis instances)."
  @spec rejoin_decision(facts(), non_neg_integer()) :: :ok | {:pending, String.t()}
  def rejoin_decision(facts, redis_floor) do
    with :ok <- mysql_whole(reporters(facts, "mysql"), 0, :pending) do
      redis_whole(reporters(facts, "redis"), redis_floor, :pending)
    end
  end

  defp mysql_readable(facts, [], true) do
    {:refuse, "mysql_facts_unreadable", "a MySQL group exists but no host reports it: " <> describe_errors(facts)}
  end

  defp mysql_readable(_facts, _mysql, _group?), do: :ok

  defp agents_current(_facts, false), do: :ok

  defp agents_current(facts, true) do
    case for({name, {:error, :no_agent_support}} <- facts, do: name) do
      [] ->
        :ok

      names ->
        {:refuse, "host_agent_outdated",
         "#{Enum.join(Enum.sort(names), ", ")}: the host agent has no Fusebox.DbCheck; update ops-center-host first"}
    end
  end

  defp mysql_whole([], _floor, _code), do: :ok

  defp mysql_whole(mysql, floor, code) do
    # --- Redis -----------------------------------------------------------------------
    expected =
      mysql
      |> Enum.flat_map(fn {_, m} -> [int(m["members"]), int(m["configured_members"])] end)
      |> Enum.max()
      |> max(floor)

    online = mysql |> Enum.map(fn {_, m} -> int(m["members_online"]) end) |> Enum.min()

    not_online =
      for {name, m} <- mysql,
          m["member_state"] != "ONLINE",
          do: "#{name} #{m["member_state"] || m["error"]}"

    if not_online != [] or online < expected do
      detail =
        "MySQL: #{online} of #{expected} members ONLINE" <>
          if(not_online == [], do: "", else: " (#{Enum.join(not_online, ", ")})")

      refusal_or_pending(code, detail)
    else
      :ok
    end
  end

  defp weight(m), do: int(m["member_weight"])

  defp redis_whole([], _expected, _mode), do: :ok

  defp redis_whole(redis, expected, mode) do
    masters = for {name, r} <- redis, r["role"] == "master", do: {name, r}
    replicas = for {name, r} <- redis, r["role"] != "master", do: {name, r}

    unlinked =
      for {name, r} <- replicas, r["role"] != "slave" or r["master_link_status"] != "up", do: name

    expected = max(expected, length(redis))

    case masters do
      [{master, r}] ->
        if unlinked == [] and int(r["connected_replicas"]) >= expected - 1 do
          :ok
        else
          detail =
            "Redis: master #{master} has #{int(r["connected_replicas"])} of #{expected - 1} replicas" <>
              if(unlinked == [], do: "", else: "; not linked: #{Enum.join(unlinked, ", ")}")

          refusal_or_pending(mode_code(mode, "redis_replicas_at_risk"), detail)
        end

      # --- the switches -----------------------------------------------------------------
      other ->
        names = Enum.map_join(other, ", ", &elem(&1, 0))

        refusal_or_pending(
          mode_code(mode, "redis_master_unclear"),
          "Redis: #{length(other)} masters (#{names})"
        )
    end
  end

  defp sentinel_quorum([], _quorum), do: :ok
  defp sentinel_quorum(_redis, {:ok, %{"ckquorum_ok" => true}}), do: :ok

  defp sentinel_quorum(_redis, {:ok, q}),
    do: {:refuse, "sentinel_quorum_at_risk", "Sentinel: #{q["ckquorum"] || "no quorum"}"}

  defp sentinel_quorum(_redis, other), do: {:refuse, "sentinel_quorum_at_risk", "no Sentinel answered: #{inspect(other)}"}

  defp redis_expected({:ok, %{"known_replicas" => n}}) when is_integer(n), do: n + 1
  defp redis_expected(_), do: 0

  defp mode_code(:pending, _code), do: :pending
  defp mode_code(:fence, code), do: code

  defp refusal_or_pending(:pending, detail), do: {:pending, detail}
  defp refusal_or_pending(code, detail), do: {:refuse, code, detail}

  defp switch_mysql(server, facts) do
    case primary_of(facts) do
      ^server ->
        with {:ok, candidate} <- refusal_to_error(mysql_candidate(server, facts)),
             {:ok, _} <- call(candidate, :promote_mysql, "mysql_promote_failed"),
             :ok <-
               await(
                 fn f -> primary_of(f) == candidate end,
                 "mysql_switch_unverified",
                 "#{candidate} is not the primary"
               ) do
          {:ok, "MySQL primary #{server} -> #{candidate}"}
        end

      _ ->
        {:ok, "MySQL primary not on #{server}"}
    end
  end

  defp switch_redis(server, facts) do
    case master_of(facts) do
      ^server ->
        with {:ok, via} <- sentinel_host(server, facts),
             {:ok, _} <- call(via, :failover_redis, "redis_failover_failed"),
             :ok <-
               await(
                 fn f ->
                   master_of(f) not in [nil, server] and
                     redis_whole(reporters(f, "redis"), 0, :pending) == :ok
                 end,
                 "redis_switch_unverified",
                 "no other host became the Redis master with its replicas"
               ) do
          {:ok, "Redis master #{server} -> #{master_of(facts_fun().())} (via #{via})"}
        end

      _ ->
        {:ok, "Redis master not on #{server}"}
    end
  end

  defp refusal_to_error({:refuse, code, detail}), do: {:error, code, detail}
  defp refusal_to_error(ok), do: ok

  defp call(server, action, code) do
    case call_fun().(server, action) do
      {:ok, body} -> {:ok, body}
      other -> {:error, code, "#{server}: #{inspect(other, limit: 5)}"}
    end
  end

  defp await(done?, code, detail) do
    deadline = System.monotonic_time(:millisecond) + verify_timeout_ms()
    do_await(done?, deadline, code, detail)
  end

  defp do_await(done?, deadline, code, detail) do
    cond do
      done?.(facts_fun().()) ->
        # --- facts ---------------------------------------------------------------------------
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, code, "#{detail} within #{div(verify_timeout_ms(), 1000)} s"}

      true ->
        Process.sleep(poll_ms())
        do_await(done?, deadline, code, detail)
    end
  end

  defp primary_of(facts) do
    Enum.find_value(reporters(facts, "mysql"), fn {name, m} ->
      if m["member_state"] == "ONLINE" and m["member_role"] == "PRIMARY", do: name
    end)
  end

  defp master_of(facts) do
    case for({name, r} <- reporters(facts, "redis"), r["role"] == "master", do: name) do
      [one] -> one
      _ -> nil
    end
  end

  # A Sentinel on another host: the one on the master's own host may be the
  # next to go down.
  defp sentinel_host(server, facts) do
    case facts
         |> reporters("redis")
         |> Enum.map(&elem(&1, 0))
         |> Enum.reject(&(&1 == server))
         |> Enum.sort() do
      [via | _] -> {:ok, via}
      [] -> {:error, "no_sentinel_host", "no other host runs a Redis member to ask its Sentinel"}
    end
  end

  defp quorum_from(facts, server) do
    case sentinel_host(server, facts) do
      {:ok, via} -> call_fun().(via, :sentinel)
      {:error, _, _} -> {:error, :no_redis}
    end
  end

  defp reporters(facts, key) do
    for {name, {:ok, f}} <- facts, is_map(f), is_map(f[key]), do: {name, f[key]}
  end

  defp describe_errors(facts) do
    facts
    |> Enum.sort()
    |> Enum.map_join(", ", fn
      {name, {:error, reason}} -> "#{name} #{inspect(reason)}"
      {name, {:ok, _}} -> "#{name} reports none"
    end)
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_binary(n), do: String.to_integer(n)
  defp int(_), do: 0

  @doc false
  # Every connected host agent's DbCheck.health/0, by server name.
  def host_facts do
    FuseboxNodes.connected()
    |> Task.async_stream(fn {node, server} -> {server, rpc(node, :health)} end,
      timeout: @rpc_timeout_ms + 1_000,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, pair} -> [pair]
      _ -> []
    end)
    |> Map.new()
  end

  @doc false
  def host_call(server, action) do
    case Enum.find(FuseboxNodes.connected(), &(elem(&1, 1) == server)) do
      {node, _} -> rpc(node, action)
      nil -> {:error, :host_agent_not_connected}
    end
  end

  defp rpc(node, action) do
    :erpc.call(node, Fusebox.DbCheck, action, [], @rpc_timeout_ms)
  rescue
    e in ErlangError ->
      case e.original do
        {:exception, :undef, _} -> {:error, :no_agent_support}
        other -> {:error, other}
      end
  end

  @doc false
  # True when this control plane is configured with a MySQL group.
  def group_configured? do
    Enum.any?(MariaDBAdmin.host_names(), fn server ->
      match?({:ok, [_ | _]}, MariaDBAdmin.group_members(server))
    end)
  rescue
    _ -> false
  end

  defp cfg, do: Application.get_env(:ops_center, :sql_redis_switchover, [])
  defp facts_fun, do: cfg()[:facts_fun] || (&host_facts/0)
  defp call_fun, do: cfg()[:call_fun] || (&host_call/2)
  defp group_fun, do: cfg()[:group_fun] || (&group_configured?/0)
  defp verify_timeout_ms, do: cfg()[:verify_timeout_ms] || @verify_timeout_ms
  defp poll_ms, do: cfg()[:poll_ms] || @poll_ms
end

defmodule OpsCenter.Maintenance.PatroniSwitchover do
  @moduledoc """
  B-3045 (B-3041 slice 4): the planned Patroni switchover a reboot of the leader
  needs, as code instead of a human `patronictl` step (B-2968).

  Rebooting the leader forces an UNPLANNED promotion: the cluster waits out the
  leader's TTL, elects whoever is healthiest, and every client sees a write
  outage of unknown length. A planned switchover moves leadership in a couple of
  seconds to a member we chose and verified first.

  ## The assertions (all coded, any failure refuses)

    * a **majority view** of the cluster (`Infrastructure.Patroni.cluster/0`
      `leader_view: true`, not `divergent`) — a partitioned member's stale view
      must never be the basis for moving the leader (B-446/B-2525);
    * the majority names `leader` as the leader;
    * a **candidate**: another member that is a `replica`, `streaming`, at lag
      0, and NOT tagged `nofailover` (the db voter is, by design, B-206);
    * the candidate's **replication slot is active** on the leader
      (`pg_replication_slots`, slot named after the member);
    * after `POST /switchover`, the majority view names the candidate as
      leader within #{30}s — the move is verified, never assumed.

  ## Single writer

  `Convergers.PatroniMember` is the other thing that acts on Patroni (it
  restarts a member that is `active` but absent from the DCS). While a reboot
  wave holds a Patroni member in maintenance it stands down
  (`RebootWave.patroni_hold?/0`), so a member rejoining after its reboot is
  never "repaired" by a second writer mid-switchover (manifest §4).

  ## Credential

  `POST /switchover` is behind the REST API's basic auth (B-2030); reads stay
  open. The password is `PATRONI_RESTAPI_PASSWORD` in ops_center's env (the
  same `vault_patroni_restapi_password` Patroni itself is configured with). No
  password ⇒ a coded refusal, `:no_restapi_credential`, not an attempt.
  """

  alias OpsCenter.Infrastructure.Patroni
  alias OpsCenter.Repo
  alias OpsCenter.Topology

  require Logger

  @verify_timeout_ms 30_000
  @poll_ms 2_000

  @doc """
  Choose the candidate for moving leadership off `leader` (pure over a
  `Patroni.cluster/0` result). `{:ok, candidate}` or `{:refuse, code, detail}`.
  """
  @spec pick_candidate({:ok, map()} | {:error, term()}, String.t()) ::
          {:ok, String.t()} | {:refuse, String.t(), String.t()}
  def pick_candidate({:ok, %{leader_view: true, divergent: false} = cluster}, leader) do
    members = cluster[:members] || []

    if current_leader(members) == leader do
      case Enum.filter(members, &eligible?(&1, leader)) do
        [] ->
          {:refuse, "no_switchover_candidate",
           "no member is a streaming replica at lag 0 without nofailover: " <>
             Enum.map_join(members, ", ", &describe/1)}

        [c | _] ->
          {:ok, c["member"]}
      end
    else
      {:refuse, "not_the_leader", "the majority names #{current_leader(members) || "nobody"} as leader, not #{leader}"}
    end
  end

  def pick_candidate({:ok, %{divergent: true}}, _leader),
    do: {:refuse, "patroni_divergent", "reachable Patroni members disagree about the cluster"}

  def pick_candidate({:ok, _}, _leader), do: {:refuse, "no_majority_view", "no majority of voters confirms a leader"}

  def pick_candidate({:error, reason}, _leader), do: {:refuse, "patroni_unreachable", inspect(reason)}

  defp eligible?(m, leader) do
    m["member"] != leader and m["role"] in ["replica", "sync_standby"] and
      m["state"] == "streaming" and
      m["lag"] == 0 and m["nofailover"] != true
  end

  defp current_leader(members), do: Enum.find_value(members, &(&1["leader"] && &1["member"]))

  defp describe(m),
    do: "#{m["member"]}(#{m["role"]}/#{m["state"]}, lag #{inspect(m["lag"])}#{if m["nofailover"], do: ", nofailover"})"

  @doc """
  Every precondition for switching `leader` over, WITHOUT acting:
  `{:ok, candidate, evidence}` or `{:refuse, code, detail}`. The reboot wave
  runs this in preflight (so a dry run reports it) and again just before
  `switchover/1`.
  """
  def preflight(leader) do
    with {:ok, candidate} <- pick_candidate(cluster_fun().(), leader),
         :ok <- slot_active(candidate),
         :ok <- credential_present() do
      {:ok, candidate,
       "patroni: #{candidate} is a streaming replica at lag 0, not nofailover, with an active " <>
         "replication slot — the planned switchover off #{leader} is safe (majority view)."}
    end
  end

  @doc """
  Move leadership off `leader` and VERIFY it moved. Re-runs `preflight/1` first.
  `{:ok, evidence}` or `{:refuse | :error, code, detail}`.
  """
  def switchover(leader) do
    with {:ok, candidate, _} <- preflight(leader),
         :ok <- post_switchover(leader, candidate),
         :ok <- await_leader(candidate, System.monotonic_time(:millisecond) + verify_timeout_ms()) do
      Logger.warning("PatroniSwitchover: leadership moved #{leader} -> #{candidate} (verified by majority view)")

      {:ok, "patroni: switched over #{leader} -> #{candidate}; majority view confirms #{candidate} leads."}
    end
  end

  @doc """
  B-3047: the raft-quorum fence. Rebooting a Patroni member (leader OR replica)
  takes one of the three raft voters away, so EVERY other configured voter must
  be a confirmed member of the majority view, and every other replica must be
  streaming. the db voter is a `vm` voter rebooted by hand: while it is down, this
  refuses the wave's several hosts reboots, so the cluster never loses two
  voters at once. `:ok` or `{:refuse, "raft_quorum_at_risk", detail}`.
  """
  def quorum_fence(server) do
    others = Enum.reject(voters_fun().(), &(is_nil(&1) or &1 == server))

    case cluster_fun().() do
      {:ok, %{leader_view: true, divergent: false, members: members}} ->
        by_name = Map.new(members, &{&1["member"], &1})

        unhealthy =
          Enum.reject(others, fn name ->
            case by_name[name] do
              %{"leader" => true} -> true
              %{"state" => s} when s in ["streaming", "running"] -> true
              _ -> false
            end
          end)

        if unhealthy == [],
          do: :ok,
          else:
            {:refuse, "raft_quorum_at_risk",
             "rebooting #{server} needs every other voter healthy; not healthy: " <>
               Enum.map_join(unhealthy, ", ", &describe_voter(&1, by_name[&1]))}

      other ->
        {:refuse, "raft_quorum_at_risk", "no healthy majority view: #{inspect(other, limit: 3)}"}
    end
  end

  defp describe_voter(name, nil), do: "#{name} (absent from the majority view)"
  defp describe_voter(_name, m), do: describe(m)

  @doc """
  After the old leader's reboot: it must be back as a streaming replica at lag 0
  in the majority view before the wave moves on. `:ok` or `{:pending, detail}`.
  """
  def rejoined?(member) do
    case cluster_fun().() do
      {:ok, %{leader_view: true, divergent: false, members: members}} ->
        case Enum.find(members, &(&1["member"] == member)) do
          %{"role" => role, "state" => "streaming", "lag" => 0} when role != "leader" -> :ok
          %{"leader" => true} -> :ok
          nil -> {:pending, "#{member} is not yet a confirmed cluster member"}
          m -> {:pending, "#{member} is #{describe(m)}"}
        end

      other ->
        {:pending, "no healthy majority view: #{inspect(other, limit: 3)}"}
    end
  end

  # --- checks -----------------------------------------------------------------

  defp slot_active(candidate) do
    case slot_fun().(candidate) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        {:refuse, "replication_slot_inactive", "slot #{candidate} exists but is not active"}

      {:ok, nil} ->
        {:refuse, "replication_slot_missing", "no replication slot named #{candidate} on the leader"}

      {:error, reason} ->
        {:refuse, "replication_slot_unreadable", inspect(reason)}
    end
  end

  @doc false
  def query_slot(candidate) do
    case Repo.query("SELECT active FROM pg_replication_slots WHERE slot_name = $1", [candidate]) do
      {:ok, %{rows: [[active]]}} -> {:ok, active}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, e} -> {:error, e}
    end
  end

  defp credential_present do
    if password() in [nil, ""],
      do:
        {:refuse, "no_restapi_credential",
         "PATRONI_RESTAPI_PASSWORD is not set on ops_center, so POST /switchover cannot authenticate (B-2030)"},
      else: :ok
  end

  # --- the action -----------------------------------------------------------

  defp post_switchover(leader, candidate) do
    case post_fun().(leader, candidate) do
      :ok -> :ok
      {:error, reason} -> {:error, "switchover_failed", inspect(reason)}
    end
  end

  @doc false
  def http_switchover(leader, candidate) do
    url = "http://#{Topology.wireguard_ip(leader)}:8008/switchover"

    case Req.post(url,
           json: %{"leader" => leader, "candidate" => candidate},
           auth: {:basic, "#{user()}:#{password()}"},
           receive_timeout: 30_000,
           retry: false
         ) do
      {:ok, %Req.Response{status: 200}} -> :ok
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {:http, status, body}}
      {:error, e} -> {:error, e}
    end
  end

  defp await_leader(candidate, deadline) do
    case cluster_fun().() do
      {:ok, %{leader_view: true, members: members}} ->
        if current_leader(members) == candidate, do: :ok, else: retry_await(candidate, deadline)

      _ ->
        retry_await(candidate, deadline)
    end
  end

  defp retry_await(candidate, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, "switchover_not_verified",
       "majority view did not name #{candidate} as leader within #{div(verify_timeout_ms(), 1000)}s"}
    else
      Process.sleep(poll_ms())
      await_leader(candidate, deadline)
    end
  end

  # --- config + seams ---------------------------------------------------------

  defp cfg, do: Application.get_env(:ops_center, :patroni_switchover, [])
  defp user, do: cfg()[:user] || "patroni"
  defp password, do: cfg()[:password]
  defp verify_timeout_ms, do: cfg()[:verify_timeout_ms] || @verify_timeout_ms
  defp poll_ms, do: cfg()[:poll_ms] || @poll_ms

  defp cluster_fun, do: cfg()[:cluster_fun] || (&Patroni.cluster/0)
  defp slot_fun, do: cfg()[:slot_fun] || (&query_slot/1)
  defp post_fun, do: cfg()[:post_fun] || (&http_switchover/2)
  defp voters_fun, do: cfg()[:voters_fun] || (&Patroni.configured_voter_names/0)
end

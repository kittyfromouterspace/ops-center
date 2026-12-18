defmodule OpsCenter.Maintenance.VmRecycle do
  @moduledoc """
  B-1609: recycle ONE project VM on ONE server as an approved agent action — the
  remediation roughly ten alert classes name (schema_migrations_lagging once its
  cause is fixed, duplicate_observed_ip, app_degraded, vm_memory_pressure,
  vm_oom_killed, sidecar_mount_mismatch, recreate_suppressed, …).

  The mechanism is the operator's existing `recycle_vm` (FleetControl): fusebox
  stops the VM at its observed hash and the reconciler recreates it at
  `desired_version`. This module adds only the fences, and it refuses rather
  than guesses:

    * `:bare_metal` projects (fusebox) have no VM;
    * a PAUSED intent is an operator hold — the reconciler would not recreate;
    * a swap already in flight for the project (an open SwapAttempt);
    * more than one replica row on the server (a composed project with several
      placements there) — an agent action must not choose which placement to
      interrupt. (The underlying FleetControl mechanism CAN resolve placements
      since B-1870, and the operator-facing action accepts an explicit
      `placement`; the fence stays because the choice is a human's, not a
      fenced agent's.);
    * no HEALTHY PEER — another replica of the project, on a different server,
      health `:ok` with a fresh heartbeat. Without one the recycle takes the
      service fully down (single-homed projects: ~14 min, a human decision) —
      EXCEPT a single-homed project whose only replica is ALREADY unhealthy
      (2026-10-07: `build_agent_down` was a remediation gap because build_agent
      lives on a build host alone). The service is down either way; the recycle
      cannot take anything further down. A healthy single-homed VM is still
      refused;
    * another `recycle_vm` executed for the project inside the cooldown — read
      from the proposals table, so the bound is fleet-wide, not per process
      (the B-1043 lesson).

  `decide/1` is pure over gathered facts; `recycle/3` gathers and acts.
  """

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt

  require Ash.Query

  @cooldown_seconds 30 * 60
  @peer_fresh_seconds 5 * 60

  @type facts :: %{
          project: map(),
          intent: map() | nil,
          server: String.t(),
          replicas: [%{server: String.t(), health: atom(), last_heartbeat_at: DateTime.t() | nil}],
          open_swaps: non_neg_integer(),
          recent_recycles: non_neg_integer(),
          now: DateTime.t()
        }

  @doc "The cooldown between two recycles of the same project, in seconds."
  def cooldown_seconds, do: @cooldown_seconds

  @doc """
  Pure decision: `:ok` when every fence passes, else `{:error, reason}`.
  """
  @spec decide(facts()) :: :ok | {:error, term()}
  def decide(facts) do
    with :ok <- not_bare_metal(facts.project),
         :ok <- not_paused(facts.intent),
         :ok <- no_swap(facts.open_swaps),
         :ok <- one_replica_here(facts),
         :ok <- healthy_peer(facts) do
      cooled_down(facts.recent_recycles)
    end
  end

  @doc """
  Recycle `slug`'s VM on `server` if the fences allow. `opts[:recycle]`
  (`(slug, server) -> {:ok, text} | {:error, reason}`) and `opts[:now]` are
  injectable for tests.
  """
  @spec recycle(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def recycle(slug, server, opts \\ []) when is_binary(slug) and is_binary(server) do
    act = Keyword.get(opts, :recycle, &FleetControl.recycle/2)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, facts} <- gather(slug, server, now),
         :ok <- decide(facts) do
      act.(slug, server)
    end
  end

  # --- fences ---------------------------------------------------------------

  defp not_bare_metal(%{deploy_strategy: :bare_metal}), do: {:error, :bare_metal_has_no_vm}
  defp not_bare_metal(_), do: :ok

  defp not_paused(%{paused: true}), do: {:error, :project_paused}
  defp not_paused(_), do: :ok

  defp no_swap(0), do: :ok
  defp no_swap(_), do: {:error, :swap_in_flight}

  defp one_replica_here(%{replicas: replicas, server: server}) do
    case Enum.count(replicas, &(&1.server == server)) do
      0 -> {:error, {:no_replica_on_server, server}}
      1 -> :ok
      n -> {:error, {:ambiguous_placements_on_server, n}}
    end
  end

  defp healthy_peer(%{replicas: replicas, server: server, now: now}) do
    {here, elsewhere} = Enum.split_with(replicas, &(&1.server == server))

    cond do
      Enum.any?(elsewhere, &healthy?(&1, now)) -> :ok
      elsewhere == [] and Enum.all?(here, &(not healthy?(&1, now))) -> :ok
      true -> {:error, :no_healthy_peer}
    end
  end

  defp healthy?(%{health: :ok, last_heartbeat_at: %DateTime{} = at}, now),
    do: DateTime.diff(now, at) <= @peer_fresh_seconds

  defp healthy?(_, _), do: false

  defp cooled_down(0), do: :ok
  defp cooled_down(_), do: {:error, :recycled_recently}

  # --- gather -----------------------------------------------------------------

  defp gather(slug, server_name, now) do
    with {:ok, project} <- project(slug),
         {:ok, _server} <- server(server_name) do
      {:ok,
       %{
         project: project,
         intent: intent(project),
         server: server_name,
         replicas: replicas(project),
         open_swaps: open_swaps(project),
         recent_recycles: recent_recycles(slug, now),
         now: now
       }}
    end
  end

  defp project(slug) do
    case Project.by_slug(slug, authorize?: false) do
      {:ok, %Project{} = p} -> {:ok, p}
      {:ok, [%Project{} = p | _]} -> {:ok, p}
      _ -> {:error, {:unknown_project, slug}}
    end
  end

  defp server(name) do
    case Server.by_name(name, authorize?: false) do
      {:ok, %Server{} = s} -> {:ok, s}
      {:ok, [%Server{} = s | _]} -> {:ok, s}
      _ -> {:error, {:unknown_server, name}}
    end
  end

  defp intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> OpsCenter.Ash.SafeRead.read_one(authorize?: false)
    |> case do
      {:ok, %ProjectIntent{} = i} -> i
      _ -> nil
    end
  end

  defp replicas(project) do
    ReplicaState
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.Query.load(:server)
    |> Ash.read!(authorize?: false)
    |> Enum.map(fn r ->
      %{
        server: r.server && r.server.name,
        health: r.health,
        last_heartbeat_at: r.last_heartbeat_at
      }
    end)
  end

  defp open_swaps(project) do
    SwapAttempt
    |> Ash.Query.filter(project_id == ^project.id and is_nil(ended_at))
    |> Ash.count!(authorize?: false)
  end

  defp recent_recycles(slug, now) do
    since = DateTime.shift(now, second: -@cooldown_seconds)

    AgentActionProposal
    |> Ash.Query.filter(tool_name == "recycle_vm" and status == :executed and executed_at > ^since)
    |> Ash.read!(authorize?: false)
    |> Enum.count(&(Map.get(&1.tool_args || %{}, "project") == slug))
  end
end

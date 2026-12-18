defmodule OpsCenter.Jobs.BootTokenRefresher do
  @moduledoc """
  B-069: keep an *unconsumed* boot token alive on a still-running VM so a
  VM whose first bootstrap hasn't succeeded yet can self-heal.

  ## The trap this closes

  The actuator issues a short-TTL boot token at `start_vm_for_version`
  time and Fusebox writes it to `/run/ops/boot-token`. The in-VM
  `OpsCenter.Runtime.Secrets.bootstrap()` reads it on **every** BEAM start and
  POSTs it to OpsCenter to fetch its env bundle. Once a token is consumed
  even once, every later heart-restart re-fetches the same frozen bundle
  forever (the idempotent + idempotent-despite-disabled paths in
  `Secrets.consume_token`).

  The dead-end is the *first* bootstrap: if it can't complete before the
  TTL lapses — e.g. the OpsCenter front door is down (2026-06-03, ~40 min)
  — the token is `consumed_at: nil` and expired, so `consume_token` returns
  `{:error, :expired}` forever. Crucially, **heart cannot recover from
  this on its own**: `HEART_COMMAND` re-execs `bin/<release> daemon`
  *inside the VM* and never routes back through Fusebox, so each restart
  re-reads the same dead token file.

  ## The fix

  This worker is the out-of-band refresher. Every minute it finds active,
  never-consumed tokens (`VmBootToken.refresh_candidates`) whose VM Fusebox
  still reports running (a fresh `ReplicaState` heartbeat with the matching
  `vm_name`), and when the token is near expiry it rotates it
  (`Secrets.refresh_boot_token` — fresh random token + fresh TTL on the
  same row) and re-pushes the new token onto the running VM
  (`Fusebox.ControlPlane.push_boot_token` over RPC). Heart keeps restarting
  the VM; each post-recovery bootstrap attempt now finds a live token and
  succeeds, after which `consumed_at` is set and the row drops out of the
  candidate set automatically (and `TokenLifecycle` disables it on healthy
  convergence).

  ## Only while still bootstrapping (B-105 root fix), gated on PER-REPLICA app liveness

  The refresh is gated on the VM being **present AND its own app not alive**
  (`refreshable_replica?/2`). Liveness is the in-VM `ReplicaState.app_last_heartbeat_at`
  pulse — **not** `ReplicaState.health`, and no longer the per-project `/health` probe.

  Why not `ReplicaState.health` (B-246): it is stamped `:ok` by the host
  `Fusebox.HeartbeatPump` for any *kernel-running* firecracker, even when the app
  inside is crash-looping (e.g. a secrets-401 boot loop). The original `not healthy?`
  gate read that masked `:ok` and so **skipped the very VMs that needed a fresh
  token** — the 2026-06-17 blog 8.5 h outage: its first token lapsed unconsumed,
  the refresher saw `health: :ok` and never re-minted, and the VM stayed wedged
  until a manual `fusebox-ctl stop`.

  Why not the per-project `/health` probe either: `HealthCheck` rows are keyed by
  **project**, not replica, so any one serving replica marked the whole project
  "serving" and suppressed the refresh of a wedged sibling. That is exactly what
  happened to example_app's `compute` placement on a build host (2026-07-23): the app
  never bootstrapped, but example_app served fine on several hosts, so the project read
  as serving and the refresher never even attempted a push. `app_last_heartbeat_at`
  is per-replica and is the app's own pulse, so a wedged replica is now judged on
  its own evidence.

  A genuinely-up app has consumed its token and dropped out of the candidate set;
  the B-105 frozen-env VM still beats and so is still skipped — no churn.

  ## Placement-aware push (B-697)

  The push must name the VM exactly as Fusebox does. Since the B-410 per-placement
  re-key, `Fusebox.ControlPlane.vm_name/3` renders `<slug>-<placement>-<hash12>`
  for any placement other than `default`. This worker used to call
  `push_boot_token/3`, which defaults the placement to `nil` and therefore resolves
  the legacy `<slug>-<hash12>` — a VM that does not exist on a host running a named
  placement. The push returned `{:error, :not_found}`, so a placement VM could
  **never** receive a refreshed token and stayed in a 401 boot loop forever.

  Found on example_app's `compute` placement (a build host, 2026-07-23) — the first
  genuinely new placement since B-410. Now passes `placement_name:` explicitly,
  read from the matching `ReplicaState`.

  ## Minting when there is no row at all (B-339)

  Rotation needs a row to rotate. A VM whose token row is GONE — the pre-B-1549
  pruner deleted every consumed row a day after issue — has none, so its restart
  401s (`invalid_token` = not found) in a heart loop this worker used to be blind
  to. For a replica that is present, whose app HAS heartbeated before (a real
  bootstrapping app, not a pump-only entry like `fusebox@…`) but is not alive now,
  and that has no token row of any status, this worker mints a fresh token and
  pushes it. From the next tick the row is an ordinary refresh candidate, and the
  heart loop's next attempt consumes it. Healthy VMs are never touched, so no
  extra bearer credential is minted for a VM that isn't trying to boot.

  Why rotate instead of just extending `expires_at`: rotation preserves the
  short-TTL security posture (manifest §1.4 boot-token design) — a *leaked*
  old token still dies on its original schedule; only the VM Fusebox
  confirms running receives the fresh one. A VM that is **not** present
  (reaped/replaced) is never refreshed, so its token expires naturally,
  bounding the replay window.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.VmBootToken
  alias OpsCenter.Infrastructure.FirecrackerManager

  require Ash.Query
  require Logger

  # A VM is "present" if Fusebox reported a heartbeat this recently. Three
  # heartbeat cadences of grace (the pump runs ~30s) plus slack.
  @present_window_seconds 180

  # Rotate a token once it has this little validity left, so it never
  # actually expires while the VM keeps trying to bootstrap. With the 300s
  # default TTL and a 1-minute tick this rotates roughly every ~2.5 min.
  @refresh_lead_seconds 150

  # Per-server RPC budget for the boot-token push (a single SSH write).
  @rpc_timeout_ms 15_000

  # An in-VM app heartbeat older than this says nothing about whether *this
  # replica's* app is alive now — treat a stale (or absent) clock as "not
  # serving", i.e. eligible for refresh. Matches @present_window_seconds.
  @app_alive_seconds 180

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, tokens} <- safe_read(VmBootToken, :refresh_candidates),
         {:ok, replicas} <- safe_read(ReplicaState, :read) do
      now = DateTime.utc_now()
      replicas_by_vm = index_refreshable_vms(replicas, now)

      # B-697: the push must name the VM the same way Fusebox does, and since
      # B-410 that includes the placement. Kept as a separate map so the pure
      # `select_refreshes/3` selector (and its tests) stay boolean.
      placements_by_vm = Map.new(replicas, fn r -> {r.vm_name, r.placement_name} end)

      due = select_refreshes(tokens, replicas_by_vm, now)

      Enum.each(due, &refresh_and_push(&1, Map.get(placements_by_vm, &1.vm_name)))

      if due != [] do
        Logger.info("BootTokenRefresher: refreshed #{length(due)} unconsumed boot token(s)")
      end

      mint_missing(replicas, now)

      :ok
    else
      _ -> :ok
    end
  end

  @doc """
  Pure selector: given the candidate tokens, a `vm_name => present?` map,
  and a reference time, return the tokens whose VM is present and whose
  validity is within `#{@refresh_lead_seconds}s` of expiry (or already
  expired). Split out so it is unit-testable without a DB or a cluster.
  """
  @spec select_refreshes([struct()], %{optional(String.t()) => boolean()}, DateTime.t()) ::
          [struct()]
  def select_refreshes(tokens, present_vms, %DateTime{} = now) do
    Enum.filter(tokens, fn t ->
      Map.get(present_vms, t.vm_name, false) and near_expiry?(t, now)
    end)
  end

  defp near_expiry?(%{expires_at: %DateTime{} = expires_at}, now) do
    DateTime.diff(expires_at, now, :second) <= @refresh_lead_seconds
  end

  defp near_expiry?(_, _now), do: false

  # vm_name => true for replicas that still NEED their boot token kept alive:
  # present (fresh Fusebox heartbeat — kernel truth, manifest §1.4) AND whose own
  # app is not alive.
  #
  # B-105: a VM whose app is genuinely up has consumed its token and dropped out
  # of the candidate set; the frozen-env case still beats, so it is skipped here
  # too (no churn). A crash-looping VM never beats, so it stays eligible and keeps
  # getting a live token until it boots — the B-246 fix for the host-pump `:ok`
  # mask that wedged blog for 8.5 h.
  defp index_refreshable_vms(replicas, now) do
    replicas
    |> Enum.filter(&refreshable_replica?(&1, now))
    |> Map.new(fn r -> {r.vm_name, true} end)
  end

  @doc """
  True when a replica still needs its boot token refreshed: its VM is present
  (fresh Fusebox heartbeat) and *its own* app is not alive (no fresh in-VM
  `app_last_heartbeat_at` — still bootstrapping or crash-looping). Public + pure
  for tests.
  """
  def refreshable_replica?(replica, now) do
    present?(replica, now) and not app_alive?(replica, now)
  end

  # Per-replica app liveness. A nil clock means the app has NEVER posted an in-VM
  # heartbeat — for this worker that is the primary refresh case (it never
  # bootstrapped), which is why this does NOT take the nil-clock exemption that
  # `AppHeartbeatStale` and the reconciler's B-284/B-337 paths take: they are
  # avoiding false alarms, we are trying to unwedge a VM that never came up.
  defp app_alive?(%{app_last_heartbeat_at: %DateTime{} = ts}, now),
    do: DateTime.diff(now, ts, :second) <= @app_alive_seconds

  defp app_alive?(_, _now), do: false

  defp present?(%{vm_name: vm, last_heartbeat_at: %DateTime{} = ts}, now) when is_binary(vm) and vm != "" do
    DateTime.diff(now, ts, :second) <= @present_window_seconds
  end

  defp present?(_, _now), do: false

  defp refresh_and_push(token, placement_name) do
    with {:ok, %{token: new_token}} <- Secrets.refresh_boot_token(token),
         :ok <-
           push(token.server_name, token.slug, token.artifact_hash, new_token, placement_name) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "BootTokenRefresher: refresh/push failed slug=#{token.slug} server=#{token.server_name} vm=#{token.vm_name} reason=#{inspect(reason)}"
        )

        :error
    end
  end

  defp push(server_name, slug, artifact_hash, token, placement_name) do
    node = FirecrackerManager.fusebox_node(server_name)
    FirecrackerManager.ensure_fusebox_cookie(node)

    case :rpc.call(
           node,
           Fusebox.ControlPlane,
           :push_boot_token,
           [slug, artifact_hash, token, [placement_name: placement_name]],
           @rpc_timeout_ms
         ) do
      :ok -> :ok
      {:error, _} = err -> err
      {:badrpc, reason} -> {:error, {:rpc, reason}}
      other -> {:error, {:unexpected, other}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  B-339 pure selector: the replicas that need a boot token MINTED. Present and app
  not alive (`refreshable_replica?/2`), an app that HAS posted an in-VM heartbeat
  before (pump-only entries such as `fusebox@…` never have), a known running
  version and server, and no token row of any status for `{server_name, vm_name}`.
  Public + pure so tests need no DB or cluster.
  """
  @spec select_mints([map()], MapSet.t(), %{optional(term()) => String.t()}, DateTime.t()) :: [
          map()
        ]
  def select_mints(replicas, token_keys, server_name_by_id, %DateTime{} = now) do
    Enum.filter(replicas, fn replica ->
      server_name = Map.get(server_name_by_id, replica.server_id)

      mint_eligible?(replica, now) and is_binary(server_name) and
        is_binary(replica.observed_version) and replica.observed_version != "" and
        not MapSet.member?(token_keys, {server_name, replica.vm_name})
    end)
  end

  defp mint_eligible?(replica, now),
    do: match?(%DateTime{}, replica.app_last_heartbeat_at) and refreshable_replica?(replica, now)

  # Reads tokens, projects and servers only when some replica is app-dead, so the
  # healthy fleet costs nothing beyond the ReplicaState read perform/1 already did.
  defp mint_missing(replicas, now) do
    candidates = Enum.filter(replicas, &mint_eligible?(&1, now))

    if candidates != [] do
      vm_names = Enum.map(candidates, & &1.vm_name)

      with {:ok, rows} <- safe_read_query(Ash.Query.filter(VmBootToken, vm_name in ^vm_names)),
           {:ok, projects} <- safe_read(Project, :read),
           {:ok, servers} <- safe_read(Server, :read) do
        token_keys = MapSet.new(rows, &{&1.server_name, &1.vm_name})
        server_name_by_id = Map.new(servers, &{&1.id, &1.name})
        project_by_id = Map.new(projects, &{&1.id, &1})

        due = select_mints(candidates, token_keys, server_name_by_id, now)
        minted = Enum.count(due, &(mint_and_push(&1, project_by_id, server_name_by_id) == :ok))

        if due != [] do
          Logger.warning(
            "BootTokenRefresher: minted #{minted}/#{length(due)} boot token(s) for app-dead VMs with no token row (B-339)"
          )
        end
      end
    end

    :ok
  end

  defp mint_and_push(replica, project_by_id, server_name_by_id) do
    server_name = Map.fetch!(server_name_by_id, replica.server_id)

    with %{} = project <- Map.get(project_by_id, replica.project_id),
         {:ok, %{token: token}} <-
           Secrets.issue_boot_token(
             project,
             server_name,
             replica.observed_version,
             replica.vm_name,
             config_hash: replica.observed_config_hash
           ),
         :ok <-
           push(
             server_name,
             project.slug,
             replica.observed_version,
             token,
             replica.placement_name
           ) do
      Logger.info("BootTokenRefresher: minted + pushed boot token server=#{server_name} vm=#{replica.vm_name}")

      :ok
    else
      nil ->
        :error

      {:error, reason} ->
        Logger.warning(
          "BootTokenRefresher: mint/push failed server=#{server_name} vm=#{replica.vm_name} reason=#{inspect(reason)}"
        )

        :error
    end
  end

  defp safe_read_query(query) do
    {:ok, Ash.read!(query, authorize?: false)}
  rescue
    e ->
      Logger.warning("BootTokenRefresher.safe_read_query failed: #{Exception.message(e)}")
      {:error, :read_failed}
  end

  defp safe_read(resource, action) do
    {:ok, Ash.read!(resource, action: action, authorize?: false)}
  rescue
    e ->
      Logger.warning("BootTokenRefresher.safe_read #{inspect(resource)}.#{action} failed: #{Exception.message(e)}")

      {:error, :read_failed}
  catch
    kind, reason ->
      Logger.warning("BootTokenRefresher.safe_read #{inspect(resource)}.#{action} threw #{kind}: #{inspect(reason)}")

      {:error, :read_failed}
  end
end

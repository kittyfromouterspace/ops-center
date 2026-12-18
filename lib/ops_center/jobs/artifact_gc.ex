defmodule OpsCenter.Jobs.ArtifactGc do
  @moduledoc """
  Two-phase garbage collection for `BuildArtifact` rows + their on-disk
  files. Runs hourly via Oban Cron.

  Manifest §5.1 #6: bound disk growth without ever deleting an artifact
  that's still referenced by a project's desired state.

  ## Phase 1 — mark eligible

  Any `:ready` artifact older than `@keep_window_seconds` AND not
  referenced by `ProjectIntent.desired_version` is transitioned
  `:ready` → `:gc_eligible`. The status flip is visible on the drift
  dashboard before any file is touched (manifest §1.6 — visibility
  before action).

  ## Phase 2 — delete

  After a `@grace_window_seconds` cool-down (gives operators a chance
  to spot a mistake and rollback `desired_version`), `:gc_eligible`
  rows have their files removed via RPC on every known server, then
  the Ash row is destroyed. If any peer delete fails (RPC down, fs
  error), the row stays `:gc_eligible` for the next tick.

  Two 2026-06-07 incident lessons baked in:

    * The grace window gates on `gc_eligible_at` (set once at the
      status transition), NOT `updated_at` — the Fusebox inventory
      reconciliation used to touch every row every cycle, so an
      `updated_at`-based grace never expired and GC never deleted a
      single file (stores reached 381/615 GB and saturated the Patroni
      leader's disk).
    * The rm targets every server in the `Server` resource rather than
      iterating `present_on_servers` — that column mixes naming
      conventions (B-106: `an old host` vs `opscenter1`), and an
      unresolvable name would defer the row forever. `:enoent` is
      success, so deleting on a server that never had the file is a
      no-op.

  ## Why not just delete on age

  Pinning by `desired_version` is the operator override: rolling back
  to an older artifact must be a single DB write, not a "did GC eat
  the file" diagnosis. Pausing a project freezes its current desired
  artifact too — paused projects are still pinned.

  Bare-metal projects (deploy_strategy: :bare_metal) ship `.tar.gz`,
  VM projects ship `.ext4`. We try both extensions on delete and
  treat :enoent as success.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: FuseboxActuator
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Repo

  require Logger

  @keep_window_seconds 7 * 24 * 3600
  @grace_window_seconds 24 * 3600
  @rm_rpc_timeout_ms 10_000

  @impl Oban.Worker
  def perform(_job) do
    mark_eligible()
    delete_eligible()
    :ok
  end

  defp mark_eligible do
    {:ok, %{rows: rows}} =
      Repo.query(
        """
        SELECT ba.id::text
        FROM build_artifacts ba
        WHERE ba.status = 'ready'
          AND ba.inserted_at < (now() at time zone 'utc') - make_interval(secs => $1)
          AND NOT EXISTS (
            SELECT 1 FROM project_intents pi
            WHERE pi.desired_version = ba.artifact_hash
          )
        """,
        [@keep_window_seconds]
      )

    rows
    |> Enum.map(fn [id] -> id end)
    |> Enum.each(&mark_eligible_one/1)
  end

  defp mark_eligible_one(id) do
    case Ash.get(BuildArtifact, id, authorize?: false) do
      {:ok, ba} ->
        Logger.info(
          "ArtifactGc marking :gc_eligible artifact_hash=#{String.slice(ba.artifact_hash || "", 0, 12)} project_id=#{ba.project_id} age_days=#{div(DateTime.diff(DateTime.utc_now(), ba.inserted_at, :second), 86_400)}"
        )

        ba
        |> Ash.Changeset.for_update(:mark_status, %{new_status: :gc_eligible}, authorize?: false)
        |> Ash.update(authorize?: false)
        |> case do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("ArtifactGc mark_eligible_one update failed id=#{id} reason=#{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.warning("ArtifactGc mark_eligible_one get failed id=#{id} reason=#{inspect(reason)}")
    end
  end

  defp delete_eligible do
    # Gate on gc_eligible_at, never updated_at — unrelated writers (the
    # Fusebox inventory reconciliation) touch updated_at continuously,
    # which kept every row inside the grace window forever (2026-06-07).
    # A NULL gc_eligible_at (rows marked before the column existed) is
    # treated as past-grace: those rows have been eligible for weeks.
    {:ok, %{rows: rows}} =
      Repo.query(
        """
        SELECT ba.id::text
        FROM build_artifacts ba
        WHERE ba.status = 'gc_eligible'
          AND (
            ba.gc_eligible_at IS NULL
            OR ba.gc_eligible_at < (now() at time zone 'utc') - make_interval(secs => $1)
          )
        """,
        [@grace_window_seconds]
      )

    rows
    |> Enum.map(fn [id] -> id end)
    |> Enum.each(&delete_eligible_one/1)
  end

  defp delete_eligible_one(id) do
    case Ash.get(BuildArtifact, id, load: [:project], authorize?: false) do
      {:ok, ba} ->
        attempt_delete(ba)

      {:error, reason} ->
        Logger.warning("ArtifactGc delete_eligible_one get failed id=#{id} reason=#{inspect(reason)}")
    end
  end

  defp attempt_delete(%BuildArtifact{} = ba) do
    project = ba.project

    case rm_on_all_servers(project, ba) do
      :ok ->
        Logger.info(
          "ArtifactGc destroying row artifact_hash=#{String.slice(ba.artifact_hash || "", 0, 12)} project=#{project.slug}"
        )

        ba
        |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false)
        |> Ash.destroy(authorize?: false)
        |> case do
          :ok ->
            :ok

          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("ArtifactGc destroy failed id=#{ba.id} reason=#{inspect(reason)}")
        end

      {:error, failures} ->
        Logger.warning(
          "ArtifactGc deferring row artifact_hash=#{String.slice(ba.artifact_hash || "", 0, 12)} project=#{project.slug} failures=#{inspect(failures)}"
        )
    end
  end

  # Try to delete the file on EVERY known server — not just the ones in
  # present_on_servers. That column mixes naming conventions (B-106) and
  # an unresolvable name (`opscenter1` vs `an old host`) used to defer the
  # row forever; :enoent is success, so over-deleting is a no-op.
  # Returns :ok if all servers succeeded. Returns {:error, list}
  # listing which servers failed and why — the row then stays
  # :gc_eligible for the next tick (a downed peer must not let a file
  # outlive its row).
  defp rm_on_all_servers(%Project{} = project, %BuildArtifact{} = ba) do
    case known_servers() do
      [] ->
        # No Server rows readable → a vacuous "all zero servers
        # succeeded" must not destroy the row while files survive on
        # disk somewhere. Defer.
        {:error, [{:no_known_servers, :refusing_vacuous_delete}]}

      servers ->
        results =
          Enum.map(servers, fn server_name ->
            {server_name, rm_one_server(project, ba, server_name)}
          end)

        case Enum.reject(results, fn {_, r} -> r == :ok end) do
          [] -> :ok
          failures -> {:error, failures}
        end
    end
  end

  defp known_servers do
    case Ash.read(OpsCenter.Domain.Server, authorize?: false) do
      {:ok, servers} ->
        servers
        |> Enum.reject(&(&1.status == :offline))
        |> Enum.map(& &1.name)
        |> artifact_hosts()

      _ ->
        []
    end
  end

  @doc """
  Pure: of the non-`:offline` server names, the ones that can actually hold an
  artifact — those the fusebox host config knows how to reach. Public for tests.

  TWO independent filters, because they answer different questions and each has
  already been the cause of a stall:

    * **status** (applied by the caller) is OPERATOR INTENT. An `:offline`,
      decommissioned box is gone for good, so its unreachable RPC must not defer
      GC forever — that stalled 122 artifacts past 2x grace (B-254). Reachable
      `:draining`/`:maintenance` hosts still get cleaned, preserving the "a
      downed peer must not let a file outlive its row" guard.

    * **fusebox config** (here) is STRUCTURE. `FLEET_SERVERS` names the hosts
      that run fusebox; it is the same list that supplies their WireGuard and
      management IPs, so `FuseboxActuator.resolve_node/1` can only ever resolve
      a host in it. Asking for any other host is not a transient failure, it is
      a request that can never succeed.

  Status alone cannot express "this host structurally has no fusebox", and that
  gap stalled GC again on 2026-08-01 (B-866): B-822 correctly added the db voter — a
  `db_voters` host with a PG replica, a raft vote and every offsite backup, and
  deliberately NO fusebox — to the `servers` table. It is `:online`, so it
  passed the status filter, and every delete then deferred on
  `{"server3", {:error, :node_unreachable}}`. Twelve artifacts, 2.7 days,
  growing. B-822's own `code_reality` predicted exactly this and recorded it as
  unverified: *"adding a non-Firecracker row may surface assumptions elsewhere."*

  Fails SAFE in both directions. A host in the fusebox config with no `Server`
  row is still targeted (a file must not outlive its row); a host in the DB that
  fusebox cannot reach is skipped (it never held the file). An empty result hits
  the caller's `:refusing_vacuous_delete` guard rather than destroying rows.
  """
  @spec artifact_hosts([String.t()]) :: [String.t()]
  def artifact_hosts(online_names) do
    fusebox_hosts = MapSet.new(FirecrackerManager.configured_servers())

    Enum.filter(online_names, &MapSet.member?(fusebox_hosts, &1))
  end

  defp rm_one_server(%Project{} = project, %BuildArtifact{} = ba, server_name) do
    case FuseboxActuator.resolve_node(%{name: server_name}) do
      {:ok, node} ->
        # The actuator pre-flight already checks node reachability for
        # apply_*; do the same here so we don't time out on a downed
        # peer for the full RPC window.
        if Node.ping(node) == :pong do
          delete_paths(node, project.slug, ba.artifact_hash)
        else
          {:error, :node_unreachable}
        end

      {:error, _} = err ->
        err
    end
  end

  # An artifact may have shipped as either .ext4 (VM project) or .tar.gz
  # (bare-metal project). We don't need to know which from OpsCenter —
  # try both, treat :enoent as already-gone.
  defp delete_paths(node, slug, hash) do
    paths = [
      "/var/lib/firecracker/artifacts/#{slug}/#{hash}.ext4",
      "/var/lib/firecracker/artifacts/#{slug}/#{hash}.tar.gz"
    ]

    Enum.reduce_while(paths, :ok, fn path, _ ->
      case :rpc.call(node, File, :rm, [path], @rm_rpc_timeout_ms) do
        :ok -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {path, reason}}}
        {:badrpc, reason} -> {:halt, {:error, {:rpc, reason}}}
      end
    end)
  end
end

defmodule OpsCenterWeb.PlatformHealthLive do
  @moduledoc """
  Platform health (B-5404 step 2): the platform's own components, moved off
  /drift so Drift answers one question (does what runs match what should
  run?). Fusebox peers, the search index and its base snapshots, the edge's
  cron deny rules and the cron files against the DB. Fleet operators only.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.ControlPlane.PeerHealth
  alias OpsCenter.Infrastructure.HAProxyConfigSync
  alias OpsCenter.PubSub.Broadcaster

  on_mount {OpsCenterWeb.LiveUserAuth, {:require, :fleet}}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Broadcaster.subscribe(:peer_health)

    {:ok,
     socket
     |> assign(
       page_title: OpsCenterWeb.Nav.title(:platform),
       peers: peer_snapshot(),
       search_index: load_search_index()
     )
     |> load_cron_edge()}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    PeerHealth.probe_now()

    {:noreply,
     socket
     |> assign(peers: peer_snapshot(), search_index: load_search_index())
     |> load_cron_edge()}
  end

  @impl true
  def handle_info({:peer_health, _payload}, socket) do
    {:noreply, assign(socket, peers: peer_snapshot())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:platform)}
      subtitle="The platform's own components: host agents, search index, edge rules for crons."
    />

    <div class="mb-4 flex items-center gap-2">
      <.button phx-click="refresh" variant="secondary" size="sm">Refresh</.button>
      <.link navigate={~p"/drift"} class="link text-sm">Version drift is on Drift</.link>
    </div>

    <div :if={@peers == %{}} class="mb-4 text-xs text-base-content/50">
      No host agent has reported yet.
    </div>

    <div :if={@peers != %{}} class="mb-4 flex flex-wrap gap-2 text-xs font-mono">
      <div class="opacity-70 self-center mr-2">FUSEBOX PEERS //</div>
      <div
        :for={{server, status} <- Enum.sort(@peers)}
        class={"badge gap-2 " <> peer_badge_class(status.status)}
      >
        <span class="font-bold">{server}</span>
        <span>{peer_status_label(status)}</span>
      </div>
    </div>

    <%!-- B-094 §4: per-node search-index observed state (active/active since
          Phase 2 — each node builds its own index; divergence is the drift). --%>
    <div :if={@search_index.replicas != []} class="mb-4 flex flex-wrap gap-2 text-xs font-mono">
      <div class="opacity-70 self-center mr-2">SEARCH INDEX //</div>
      <div
        :for={r <- @search_index.replicas}
        class={"badge gap-2 " <> index_replica_badge_class(r, @search_index.replicas)}
      >
        <span class="font-bold">{r.server_name}</span>
        <span>{format_doc_count(r.doc_count)} docs</span>
        <span :if={r.is_indexing}>· indexing</span>
      </div>
      <div class="badge badge-outline gap-2">
        <span>divergence {index_divergence_pct(@search_index.replicas)}%</span>
      </div>
      <div :if={@search_index.latest_snapshot} class="badge badge-outline gap-2">
        <span class="opacity-70">snapshot</span>
        <span class="font-bold">
          {String.slice(@search_index.latest_snapshot.artifact_hash, 0, 12)}
        </span>
        <span :if={@search_index.latest_snapshot.size_bytes}>
          {Float.round(@search_index.latest_snapshot.size_bytes / 1_073_741_824, 2)} GiB
        </span>
        <span>on {Enum.join(@search_index.latest_snapshot.present_on_servers, "+")}</span>
      </div>
    </div>

    <%!-- B-279 acceptance #4: per-dataset meili base-snapshot usage (build box +
          serving recv-bases). A climbing snapshot count / usedbysnapshots on a
          dataset = a leaking ZFS-incremental GC (the B-205 invisibility, where
          rpool/meili silently grew to 519 G / 441 snapshots). Empty until the
          transport cutover configures serving_targets. --%>
    <div :if={@search_index.base_snapshots != []} class="mb-4 flex flex-wrap gap-2 text-xs font-mono">
      <div class="opacity-70 self-center mr-2">MEILI BASE SNAPSHOTS //</div>
      <div
        :for={b <- @search_index.base_snapshots}
        class={"badge gap-2 " <> base_snapshot_badge_class(b)}
      >
        <span class="font-bold">{b.server}</span>
        <span class="opacity-70">{b.role}</span>
        <span :if={b[:error]}>unreachable</span>
        <span :if={!b[:error]}>{b.snapshot_count} snaps</span>
        <span :if={!b[:error] and b.usedbysnapshots_bytes}>
          {format_gib(b.usedbysnapshots_bytes)} GiB
        </span>
      </div>
    </div>

    <%!-- B-21: edge deny rules for declared cron paths --%>
    <div class="mt-8" id="cron-edge-rules">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class="text-sm font-bold tracking-wider text-primary uppercase">
          Edge: cron paths refused
        </h3>
        <span class="flex-1 h-px bg-primary/10"></span>
        <span class="badge badge-sm font-mono">{length(@cron_edge_rules)}</span>
      </div>
      <p class="text-xs text-base-content/60 mb-2">
        Non-public project cron paths. ft_https answers 404 for these host+path prefixes; the control plane's runner calls replicas directly.
      </p>
      <div
        :if={@cron_edge_unreadable}
        id="cron-edge-unreadable"
        class="alert alert-error text-xs mb-2"
      >
        Crons could not be read: the edges keep their last deny map. Check the control plane log.
      </div>
      <div
        :if={@cron_edge_undeniable != []}
        id="cron-edge-undeniable"
        class="alert alert-error text-xs mb-2"
      >
        <span>
          <span class="badge badge-xs badge-error">not enforcing</span>
          No edge deny key for {Enum.join(@cron_edge_undeniable, ", ")}: the public edge serves these cron paths. Fix the path, or set public: true if that is intended.
        </span>
      </div>
      <div :if={@cron_edge_rules == []} class="text-xs text-base-content/40">
        No non-public cron paths declared.
      </div>
      <table :if={@cron_edge_rules != []} class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Host + path prefix</th>
            <th class="uppercase text-xs tracking-wider">Cron</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{key, cron} <- @cron_edge_rules}>
            <td class="font-mono text-xs">{key}</td>
            <td class="font-mono text-xs">{cron}</td>
          </tr>
        </tbody>
      </table>
      <div class="flex flex-wrap gap-2 mt-2 text-xs">
        <span :if={@cron_edge_live == nil} class="text-base-content/40">reading edges…</span>
        <span :for={{server, status} <- @cron_edge_live || []} class="flex items-center gap-1">
          <span class="font-mono">{server}</span>
          <span class={"badge badge-xs " <> elem(cron_edge_badge(status), 0)}>
            {elem(cron_edge_badge(status), 1)}
          </span>
        </span>
      </div>
    </div>

    <%!-- B-43: each app's .opscenter/cron.yml vs its file-managed crons --%>
    <div class="mt-8" id="cron-file-drift">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h3 class="text-sm font-bold tracking-wider text-primary uppercase">
          Crons: repository file vs DB
        </h3>
        <span class="flex-1 h-px bg-primary/10"></span>
        <span :if={match?({:ok, _}, @cron_file_drift)} class="badge badge-sm font-mono">
          {length(elem(@cron_file_drift, 1))}
        </span>
      </div>
      <p class="text-xs text-base-content/60 mb-2">
        Crons an app declares in .opscenter/cron.yml, as of its desired version, against the file-managed rows. Synced when the desired version changes; manual crons are not listed.
      </p>
      <div :if={@cron_file_drift == :error} class="alert alert-warning text-xs py-2">
        The cron files could not be compared. Check the control plane log.
      </div>
      <div :if={@cron_file_drift == {:ok, []}} class="text-xs text-base-content/40">
        Every cron file matches the DB.
      </div>
      <table :if={match?({:ok, [_ | _]}, @cron_file_drift)} class="table table-sm">
        <thead>
          <tr>
            <th class="uppercase text-xs tracking-wider">Cron</th>
            <th class="uppercase text-xs tracking-wider">Issue</th>
            <th class="uppercase text-xs tracking-wider">Detail</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={d <- elem(@cron_file_drift, 1)}>
            <td class="font-mono text-xs">{d.project}/{d.cron}</td>
            <td>
              <span class={"badge badge-xs " <> if(d.issue == :refused, do: "badge-error", else: "badge-warning")}>
                {d.issue}
              </span>
            </td>
            <td class="text-xs">{d.detail}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # B-094 §4: per-node search-index observed state + the latest snapshot
  # artifact. Same SafeRead discipline as everything else on this page —
  # /drift renders without the panel rather than 500ing.
  defp load_search_index do
    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    replicas =
      case SafeRead.read(OpsCenter.Domain.IndexReplicaState, authorize?: false) do
        {:ok, rows} -> Enum.sort_by(rows, & &1.server_name)
        _ -> []
      end

    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    latest_snapshot =
      case SafeRead.read(OpsCenter.Domain.IndexArtifact, authorize?: false) do
        {:ok, rows} ->
          rows |> Enum.sort_by(& &1.inserted_at, {:desc, NaiveDateTime}) |> List.first()

        _ ->
          nil
      end

    %{replicas: replicas, latest_snapshot: latest_snapshot, base_snapshots: load_base_snapshots()}
  end

  # Healthy keep-set ≈ confirmed bases (≤ #serving) + rollback_budget (default 3),
  # so a build box hovering ≤ ~6 snapshots is normal; past this the base-aware GC
  # is leaking (a confirmed base never advancing, or GC not running) — the B-205
  # signal. Tunable; deliberately generous so it only fires on a real leak.
  @base_snapshot_warn 8

  defp base_snapshot_badge_class(%{error: true}), do: "badge-error"

  defp base_snapshot_badge_class(%{snapshot_count: n}) when is_integer(n) and n > @base_snapshot_warn, do: "badge-warning"

  defp base_snapshot_badge_class(_), do: "badge-outline"

  defp format_gib(bytes) when is_integer(bytes), do: Float.round(bytes / 1_073_741_824, 2)
  defp format_gib(_), do: 0.0

  # B-279 acceptance #4: per-dataset meili base-snapshot usage (build box +
  # serving recv-bases), so a leaking ZFS-incremental GC is visible before it
  # bites (the B-205 invisibility). `snapshot_usage/0` RPCs the fusebox primitive
  # best-effort and returns `[]` while the transport ships dark (no serving
  # targets configured) — so this is a no-op until the cutover. Defensive like
  # `peer_snapshot/0`: /drift renders without the panel rather than 500ing.
  defp load_base_snapshots do
    MeiliReplication.snapshot_usage()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  # B-21: the edge's cron deny rules (desired, from the DB) and each edge's live
  # map. The live read is RPC to every edge, so it runs async: /drift must
  # render even when an edge does not answer.
  defp load_cron_edge(socket) do
    {rules, undeniable, unreadable} =
      case HAProxyConfigSync.cron_deny_plan() do
        {:ok, pairs, undeniable} -> {pairs, undeniable, false}
        {:error, _} -> {[], [], true}
      end

    socket =
      assign(socket,
        cron_edge_rules: rules,
        cron_edge_undeniable: undeniable,
        cron_edge_unreadable: unreadable,
        cron_edge_live: nil,
        cron_file_drift: load_cron_file_drift()
      )

    if connected?(socket),
      do: start_async(socket, :cron_edge_live, fn -> HAProxyConfigSync.cron_deny_edges() end),
      else: socket
  end

  # B-43: where each project's .opscenter/cron.yml (desired version) and its
  # file-managed crons disagree. A read failure is shown, never hidden.
  defp load_cron_file_drift do
    {:ok, OpsCenter.Crons.FileSync.drift()}
  rescue
    e ->
      require Logger

      Logger.warning("drift: cron file read failed: #{Exception.message(e)}")
      :error
  end

  @impl true
  def handle_async(:cron_edge_live, {:ok, edges}, socket), do: {:noreply, assign(socket, cron_edge_live: edges)}

  def handle_async(:cron_edge_live, {:exit, _reason}, socket), do: {:noreply, assign(socket, cron_edge_live: [])}

  defp cron_edge_badge(:in_sync), do: {"badge-success", "in sync"}

  defp cron_edge_badge({:drift, m, x}), do: {"badge-warning", "drift: #{length(m)} missing, #{length(x)} extra"}

  defp cron_edge_badge(_), do: {"badge-error", "not enforcing (unreachable or map not loaded)"}

  @doc false
  # Shared with /drift, whose overlay warning reads the same snapshot.
  def peer_snapshot do
    # Resilient against three failure modes that took down /drift on
    # 2026-05-03:
    #   1. PeerHealth process not started (Process.whereis returns nil)
    #   2. GenServer.call exits with :timeout (PeerHealth blocked on its own
    #      queue under DB pressure, all 5s wait elapsed → mount/3 crashed
    #      → 500 page)
    #   3. Any other exception during snapshot derivation
    # Drift can render with `%{}` peers (the row just hides the peer pills);
    # it cannot render at all if mount raises.
    if Process.whereis(PeerHealth) do
      try do
        PeerHealth.snapshot()
      catch
        :exit, _ -> %{}
      end
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  # B-094 §4: a replica's badge reflects fleet-wide index divergence — the
  # same thresholds MeilisearchSyncCheck alerts on (warn 5%, crit 10%), plus
  # staleness (no stats read in >5 min means the check is not running).
  defp index_replica_badge_class(replica, replicas) do
    stale? =
      DateTime.diff(DateTime.utc_now(), replica.observed_at, :second) > 300

    div_pct = index_divergence_pct(replicas)

    cond do
      stale? -> "badge-ghost"
      div_pct >= 10 -> "badge-error"
      div_pct >= 5 -> "badge-warning"
      true -> "badge-success"
    end
  end

  defp index_divergence_pct([]), do: 0.0

  defp index_divergence_pct(replicas) do
    counts = Enum.map(replicas, & &1.doc_count)
    max = Enum.max(counts)

    if max == 0 do
      0.0
    else
      Float.round((max - Enum.min(counts)) / max * 100, 3)
    end
  end

  defp format_doc_count(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 2)}M"
  defp format_doc_count(n) when n >= 1_000, do: "#{Float.round(n / 1_000, 1)}k"
  defp format_doc_count(n), do: to_string(n)

  defp peer_badge_class(:ok), do: "badge-success"
  defp peer_badge_class(:unreachable), do: "badge-error"
  defp peer_badge_class(:error), do: "badge-error"
  defp peer_badge_class(:unknown), do: "badge-ghost"
  defp peer_badge_class(_), do: "badge-ghost"

  defp peer_status_label(%{status: :ok, latency_ms: ms}) when is_integer(ms), do: "ok #{ms}ms"
  defp peer_status_label(%{status: :ok}), do: "ok"
  defp peer_status_label(%{status: :unreachable}), do: "unreachable"
  defp peer_status_label(%{status: :error, error: e}) when is_binary(e), do: "error: #{e}"
  defp peer_status_label(%{status: :error}), do: "error"
  defp peer_status_label(%{status: :unknown}), do: "probing…"
  defp peer_status_label(%{status: s}), do: to_string(s)
end

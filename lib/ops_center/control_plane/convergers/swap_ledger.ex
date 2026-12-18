defmodule OpsCenter.ControlPlane.Convergers.SwapLedger do
  @moduledoc """
  B-638: a swap-ledger self-heal Converger (manifest §2.12 / §3.8, on the B-628
  seam) — abandons ORPHANED `SwapAttempt` rows so the reconciler re-evaluates
  clean instead of holding a phantom phase to `@max_drain_seconds` (2h) and paging
  `ConvergenceStuck`.

  ## The gap this closes

  `Reconciler.Loop.maybe_abandon_dead_vm_swap` already abandons an open attempt —
  but ONLY for a `:down` replica with a dead heartbeat (the 2026-06-24 OOM trap).
  Under high deploy churn (example_app, 2026-07-16: 6 versions in 3h) a different
  orphan appears: the swap effectively SUCCEEDED — the new VM is serving on the
  target version — yet an open attempt is still stuck in `:swap_drain` waiting for
  a `drain_safe` that the (already-gone) outgoing VM will never send. The replica
  is `:ok`, not `:down`, so the existing guard misses it, and the attempt lingers
  the full 2h bound. This is the ops_center sibling of the B-631 fusebox registry
  Converger: reconcile the swap ledger against observed truth.

  ## Two orphan signatures (both require the attempt to be stale)

    * **superseded** — phase `:swap_drain` and the replica shows
      `observed_version == target_version` and `health == :ok`. The new VM is
      serving; the ledger just never closed.
    * **degenerate** — `previous_version == target_version`: there is nothing to
      swap from / reap to (reap refuses these, `swap_book.ex:68-91`). The recurring
      `previous==target` ghost row (a build host, 2026-07-16).

  Only when a replica confirms the new VM is healthy on target (superseded) or the
  attempt is structurally degenerate do we abandon — a `nil`/behind replica yields
  NOTHING, so a legitimately in-flight swap is never interrupted. A lingering old
  VM, if any, is swept by `OrphanVmReaper` (B-050).

  **B-637 inc2 liveness gate:** `observed_version == target_version` holds during
  ANY drain once the new VM serves — including a LEGITIMATE long drain whose
  outgoing VM is still finishing real work. Abandoning that would let
  `OrphanVmReaper` kill the in-flight job (the B-229 class). So a `:superseded`
  candidate is additionally gated on kernel truth (`RunningVms.gather`): abandoned
  only when the OUTGOING (`previous_version`) VM is confirmed GONE on a server we
  actually observed. `:degenerate` (no distinct outgoing) is exempt. Fail-safe: a
  scan we couldn't run never counts as "gone".

  ## Safety

  Gated by `:swap_ledger_converger_mode` (`:disabled | :shadow | :authoritative`),
  default `:shadow`: surface + log the would-abandon set, act on nothing — so the
  shadow log is validated to only ever name true orphans before graduation. Verify
  re-fetches the open attempt (§3.8 — never assume the abandon took).
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Reconciler.SwapBook
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.RunningVms

  require Ash.Query
  require Logger

  # An attempt must have sat in-phase at least this long before it can be judged an
  # orphan — well past the 15s fixed drain + a couple heartbeats, so a legitimately
  # progressing swap is never touched.
  @stale_seconds 120

  @impl true
  def name, do: :swap_ledger

  @impl true
  def interval_ms, do: to_timeout(minute: 1)

  @impl true
  def rate_limit_ms, do: to_timeout(minute: 1)

  @impl true
  def mode, do: Application.get_env(:ops_center, :swap_ledger_converger_mode, :shadow)

  @impl true
  def divergence_key(%{attempt_id: id}), do: {:swap_ledger, id}

  @impl true
  def observe do
    with {:ok, attempts} <-
           SafeRead.read(Ash.Query.filter(SwapAttempt, is_nil(ended_at)), authorize?: false),
         {:ok, replicas} <- SafeRead.read(ReplicaState, authorize?: false),
         {:ok, servers} <- SafeRead.read(Server, authorize?: false) do
      by_key = Map.new(replicas, &{replica_key(&1), &1})
      server_names = Map.new(servers, &{&1.id, &1.name})
      {:ok, %{attempts: attempts, replicas: by_key, servers: server_names}}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def diagnose(%{attempts: attempts, replicas: replicas, servers: servers}) do
    now = DateTime.utc_now()

    candidates =
      for attempt <- attempts,
          stale?(attempt.last_phase_at, now, @stale_seconds),
          replica = Map.get(replicas, replica_key(attempt)),
          reason = orphan_reason(attempt, replica),
          not is_nil(reason) do
        %{
          attempt_id: attempt.id,
          project_id: attempt.project_id,
          server_id: attempt.server_id,
          placement_name: attempt.placement_name,
          phase: attempt.phase,
          reason: reason,
          previous_version: attempt.previous_version
        }
      end

    liveness_gate(candidates, servers)
  end

  @impl true
  def converge(%{project_id: p, server_id: s, placement_name: pl, reason: reason}) do
    Logger.warning(
      "SwapLedger converger: abandoning orphaned SwapAttempt (#{reason}) project_id=#{p} server_id=#{s} placement=#{pl}"
    )

    # end_open_attempt always returns :ok (swallows errors, B-109); verify/1 is the
    # real success check.
    SwapBook.end_open_attempt(p, s, pl, :abandoned)
    :ok
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{project_id: p, server_id: s, placement_name: pl}) do
    case SwapBook.fetch_open_swap_attempt(p, s, pl) do
      nil -> :ok
      _ -> {:error, :still_open}
    end
  end

  # ---- pure decision core (tested) ----

  @doc """
  The orphan class for an open attempt given its replica, or `nil` if not an
  orphan. `:degenerate` = `previous_version == target_version` (nothing to reap);
  `:superseded` = phase `:swap_drain` and the replica is already serving the target
  healthy (the swap succeeded, the ledger didn't close). A `nil`/behind replica is
  never superseded — we only abandon when we can SEE the new VM healthy on target.
  """
  @spec orphan_reason(map(), map() | nil) :: :degenerate | :superseded | nil
  def orphan_reason(%{previous_version: pv, target_version: tv}, _replica) when is_binary(pv) and pv == tv,
    do: :degenerate

  def orphan_reason(%{phase: :swap_drain, target_version: tv}, %{observed_version: ov, health: :ok})
      when is_binary(tv) and ov == tv, do: :superseded

  def orphan_reason(_attempt, _replica), do: nil

  @doc "True iff `last_phase_at` is at least `stale_s` seconds before `now`."
  @spec stale?(DateTime.t() | nil, DateTime.t(), non_neg_integer()) :: boolean()
  def stale?(%DateTime{} = last_phase_at, now, stale_s), do: DateTime.diff(now, last_phase_at, :second) >= stale_s

  def stale?(_, _, _), do: false

  @doc """
  True iff no running VM name carries the outgoing (`previous_version`) hash — i.e.
  the OUTGOING VM is gone. `running_names` is the kernel-truth VM-name list for the
  candidate's server (from a SUCCESSFUL, covering scan). A nil `previous_version`
  (can't identify the outgoing) returns `false` — never abandon what we can't
  confirm gone.
  """
  @spec outgoing_gone?(String.t() | nil, [String.t()]) :: boolean()
  def outgoing_gone?(previous_version, running_names) when is_binary(previous_version) do
    hash12 = String.slice(previous_version, 0, 12)
    not Enum.any?(running_names, fn n -> is_binary(n) and String.contains?(n, hash12) end)
  end

  def outgoing_gone?(_previous_version, _running_names), do: false

  @doc """
  B-637 inc2 safety gate (pure): keep every `:degenerate` candidate (no distinct
  outgoing VM — `previous==target`), but keep a `:superseded` candidate ONLY when
  its server was actually OBSERVED (`covered`) AND kernel truth confirms the
  outgoing VM is gone. So a legitimate live drain (outgoing still finishing work)
  is never abandoned, and a server we couldn't scan is never assumed empty.
  """
  @spec apply_liveness([map()], %{optional(term()) => String.t()}, MapSet.t(), %{
          optional(String.t()) => [String.t()]
        }) :: [map()]
  def apply_liveness(candidates, servers, covered, running) do
    Enum.filter(candidates, fn c ->
      case c.reason do
        :degenerate ->
          true

        :superseded ->
          server = Map.get(servers, c.server_id)

          MapSet.member?(covered, server) and
            outgoing_gone?(c.previous_version, Map.get(running, server, []))

        _ ->
          false
      end
    end)
  end

  # Impure shell: only scan kernel truth when a :superseded candidate exists, then
  # apply the pure gate. Fail-safe — any scan failure yields an empty `covered`, so
  # no :superseded candidate is abandoned this tick (retried when we can see truth).
  defp liveness_gate(candidates, servers) do
    if Enum.any?(candidates, &(&1.reason == :superseded)) do
      {covered, running} = observed_running()
      apply_liveness(candidates, servers, covered, running)
    else
      candidates
    end
  end

  # {covered_server_names, %{server_name => [vm_name]}}. `covered` = a server whose
  # fusebox is connected AND whose kernel-truth scan succeeded (an errored scan is
  # excluded so an unreachable host is never misread as "no VMs → outgoing gone").
  defp observed_running do
    connected = MapSet.new(FuseboxNodes.connected(), fn {_node, s} -> s end)

    case RunningVms.gather() do
      %{error: nil, vms: vms} ->
        errored = vms |> Enum.filter(&Map.has_key?(&1, "error")) |> MapSet.new(& &1["server"])

        running =
          vms
          |> Enum.filter(&is_binary(&1["vm_name"]))
          |> Enum.group_by(& &1["server"], & &1["vm_name"])

        {MapSet.difference(connected, errored), running}

      _ ->
        {MapSet.new(), %{}}
    end
  rescue
    _ -> {MapSet.new(), %{}}
  end

  defp replica_key(%{project_id: p, server_id: s, placement_name: pl}), do: {p, s, pl}
end

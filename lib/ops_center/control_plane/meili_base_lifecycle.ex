defmodule OpsCenter.ControlPlane.MeiliBaseLifecycle do
  @moduledoc """
  B-279: the persistent-base GC lifecycle for the ZFS-incremental shard
  transport (build on a build host → serve on several hosts).

  This module is **pure** on purpose. The bytes move via the fusebox
  `meili_{snapshot,send,replica_state}` primitives (B-194), but *deciding which
  base snapshots may be destroyed* is the subtle, load-bearing part that the
  B-195/B-205 incident got wrong — so it lives here as side-effect-free functions
  that are exhaustively unit-tested (incl. the injected-failure regression) with
  no live ZFS pool in the loop.

  ## The invariant this exists to protect

  `zfs send -i base@from base@to` needs a **persistent common base snapshot** that
  exists on both the build box and the receiving host. The receiving host's
  *confirmed base* is the newest snapshot it has actually received (read back from
  its fusebox `meili_replica_state`, never assumed). If GC ever destroys a
  snapshot that is still some host's confirmed base, that host's incremental chain
  breaks and the next cycle must fall back to a full ~40 GB reseed — the exact
  B-195 failure (the base "kept getting destroyed") and the B-205 leak (GC gated
  on a step that could fail, so snapshots piled to 519 G / 441 snaps).

  So the rule is simply: **never destroy a confirmed base.** `gc_plan/3` encodes
  that, plus a small rollback budget of the newest snapshots; `safe?/2` is a
  defensive re-check the live controller runs *before* it tells fusebox to destroy
  anything (belt-and-suspenders against a bug in the keep-set).

  GC runs **every cycle**, computed from the per-host confirmed bases (read fresh
  each cycle), independent of whether any send/recv in that cycle succeeded — the
  B-205 fix. A failed send simply leaves that host's confirmed base where it was,
  so the snapshot stays in the keep-set and the next cycle re-sends from it.
  """

  @typedoc "A monotonic snapshot id (the `hwm`), lexicographically sortable. See `OpsCenter.ControlPlane.MeiliReplication.new_hwm/0`."
  @type hwm :: String.t()

  @typedoc "The fusebox-reported newest received snapshot for one serving host, or `nil` if it has never received one."
  @type confirmed_base :: hwm | nil

  @type gc_plan :: %{keep: [hwm], destroy: [hwm]}

  @doc """
  Compute which build-box snapshots to KEEP vs DESTROY this cycle.

  - `existing` — every `meili-<hwm>` snapshot that currently exists on the build
    box (from fusebox; order irrelevant).
  - `confirmed_bases` — each serving host's confirmed base (from its
    `meili_replica_state`); `nil` entries (host never received) are ignored.
  - `rollback_budget` — keep this many of the *newest* snapshots beyond the
    confirmed bases, so a just-cut-but-not-yet-confirmed hwm survives and an
    activation has something to roll back to. Must be `>= 1` in practice (so the
    freshly snapshotted hwm is never immediately GC'd); `0` is permitted and means
    "keep only confirmed bases".

  Keep-set = (confirmed bases) ∪ (newest `rollback_budget`), intersected with what
  actually exists. Everything else is destroyed. The result lists are sorted
  newest-first for stable, readable logs.
  """
  @spec gc_plan([hwm], [confirmed_base], non_neg_integer) :: gc_plan
  def gc_plan(existing, confirmed_bases, rollback_budget)
      when is_list(existing) and is_list(confirmed_bases) and is_integer(rollback_budget) and rollback_budget >= 0 do
    existing_set = MapSet.new(existing)

    bases =
      confirmed_bases
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()
      # A base that no longer exists on the build box can't be protected (and
      # signals a chain already broken upstream); intersect so we only ever
      # reason about real snapshots.
      |> MapSet.intersection(existing_set)

    newest =
      existing
      |> Enum.sort(:desc)
      |> Enum.take(rollback_budget)
      |> MapSet.new()

    keep = MapSet.union(bases, newest)
    destroy = MapSet.difference(existing_set, keep)

    %{
      keep: keep |> MapSet.to_list() |> Enum.sort(:desc),
      destroy: destroy |> MapSet.to_list() |> Enum.sort(:desc)
    }
  end

  @doc """
  Defensive invariant check the live controller runs *before* issuing destroys:
  true iff the plan would not destroy any host's confirmed base. A `false` here
  means a bug in `gc_plan/3` (or a race) — the controller must abort the GC rather
  than break an incremental chain.
  """
  @spec safe?(gc_plan, [confirmed_base]) :: boolean
  def safe?(%{destroy: destroy}, confirmed_bases) do
    bases = confirmed_bases |> Enum.reject(&is_nil/1) |> MapSet.new()
    MapSet.disjoint?(MapSet.new(destroy), bases)
  end

  @doc """
  The base-advance rule, encoding "advance only on a *confirmed* receive".

  Given a host's prior confirmed base and whether this cycle's send to it was
  confirmed-received at `hwm`, return the host's new confirmed base. On failure
  the base is unchanged — so the next cycle re-sends from the same base and GC
  keeps it. (In production the new base is *read back* from fusebox
  `meili_replica_state` rather than computed; this function documents and tests
  the contract that read-back must satisfy, and models the world in tests.)
  """
  @spec next_base(confirmed_base, hwm, boolean) :: confirmed_base
  def next_base(prior_base, _hwm, false), do: prior_base
  def next_base(_prior_base, hwm, true) when is_binary(hwm), do: hwm
end

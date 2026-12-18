defmodule OpsCenter.ControlPlane.Converger do
  @moduledoc """
  The behaviour for a **Converger** — a reconciler for ONE non-VM divergence class
  (routing, host storage, registry). Manifest §2.12 / §3.8.

  The Reconciler (§2.6) converges VM shape (version/config/placement). A Converger
  generalizes that discipline to a divergence the Reconciler doesn't key off — but
  under the same rules: observe the LOWEST source of truth (§1.4), compare to a
  desired computed from declarative state, converge with an idempotent primitive
  (§1.2), surface on /drift before acting (§1.6), be gated by its OWN mode flag,
  and NEVER fire-and-forget — a converge is verified against the re-observed truth
  (§3.8). A Converger owns exactly one class (§4 invariant 1) and never touches VM
  shape — that stays the Reconciler's.

  A module implementing this behaviour is driven uniformly by
  `OpsCenter.ControlPlane.Converger.Runner`. `HAProxyDeriver` is the first Converger
  in spirit (B-625); new classes (host storage B-630, registry B-631) implement
  this behaviour so the observe→surface→gated-converge→verify loop is not re-hand-
  wired (the omission of the verify step is exactly what 503'd app.example.com 2026-07-15).
  """

  @typedoc "Whatever the module's `observe/0` returns — the lowest source of truth."
  @type observed :: term()

  @typedoc "One divergence the module understands (its own shape); the unit of converge."
  @type divergence :: term()

  @doc "Stable atom name for logs / telemetry / drift."
  @callback name() :: atom()

  @doc """
  Per-class off-switch (§1.6), read every tick so an operator flip takes effect
  within `interval_ms/0`: `:disabled` (skip entirely) | `:shadow` (observe +
  surface + log the intended converge, DO NOT act) | `:authoritative` (converge).
  """
  @callback mode() :: :disabled | :shadow | :authoritative

  @doc "Tick interval in ms."
  @callback interval_ms() :: pos_integer()

  @doc "Observe the LOWEST source of truth (§1.4). `{:error, _}` skips this tick."
  @callback observe() :: {:ok, observed()} | {:error, term()}

  @doc "From the observed truth, the current divergences (desired vs observed). `[]` = converged."
  @callback diagnose(observed()) :: [divergence()]

  @doc "Idempotent converge of ONE divergence (§1.2). Only called in `:authoritative`."
  @callback converge(divergence()) :: :ok | {:error, term()}

  @doc """
  Re-observe and confirm the converge TOOK (§3.8 — never assume `:ok`). `{:error, _}`
  is logged/escalated and the divergence stays open for the next tick. Optional;
  omitting it treats every `converge/1` :ok as verified.
  """
  @callback verify(divergence()) :: :ok | {:error, term()}

  @doc """
  Minimum ms between converges of the SAME divergence (rate-limit so a flapping or
  un-clearing divergence can't hammer). Optional; defaults to `interval_ms/0`.
  """
  @callback rate_limit_ms() :: pos_integer()

  @doc "A stable key for a divergence (rate-limit + telemetry dedupe). Optional; defaults to the term itself."
  @callback divergence_key(divergence()) :: term()

  @doc """
  Whether exactly ONE node in the cluster may converge this class (§4 invariant 1).

  Optional, defaults to `true`: every ops_center replica runs a Runner for every
  Converger, and the Runner's rate limit lives in its own process state, so
  without a leader gate the effective floor is one converge per divergence per
  `rate_limit_ms/0` **per node**. B-1043 is what that costs — two replicas
  restarting the serving Meilisearch 46 s apart, each correctly believing it was
  within budget.

  Return `false` only for a host-local class that must genuinely act on every
  node; such a Converger then owns its own cross-node coordination.
  """
  @callback singleton?() :: boolean()

  @doc """
  How long a divergence must PERSIST before it may be converged (B-1044).

  Optional, defaults to `0` — converge on first sight, the historical behaviour.

  An `observe/0` is a sample, and a sample can catch a resource mid-transition.
  ManagedUnit read systemd `deactivating` while fusebox's meili transport was
  legitimately restarting the unit, and restarted it again — 13 times in 3 days
  on the serving search nodes. Requiring the divergence to survive a window
  distinguishes "broken" from "busy" without needing to enumerate every
  transitional state a resource might have.

  Set it to at least one `interval_ms/0` so the requirement means "seen on two
  consecutive ticks". The cost is honest: a genuine fault is converged one tick
  later. Worth it for any class whose resource has another legitimate writer.
  """
  @callback confirm_after_ms() :: non_neg_integer()

  @optional_callbacks verify: 1,
                      rate_limit_ms: 0,
                      divergence_key: 1,
                      singleton?: 0,
                      confirm_after_ms: 0
end

defmodule OpsCenter.ControlPlane.Reconciler.Actuator do
  @moduledoc """
  Behaviour for the side-effecting half of the reconciliation loop.

  The pure `Reconciler.evaluate/1` function decides *what* should
  happen for a (project, server) replica. The `Actuator` is the thing
  that *makes it happen* — typically by RPC into Fusebox to start a
  new VM or restart an existing one with new config.

  In **shadow mode** (the default), the Loop does not call the actuator
  at all. Decisions are persisted with `shadow: true` and nothing in
  reality changes. This is how we validate the model end-to-end before
  cutover.

  In **authoritative mode**, on every `:apply_version` or `:apply_config`
  decision, the Loop invokes the configured actuator. The result is
  recorded on the `ReconcilerDecision` row and broadcast back to the
  drift dashboard.

  ## Configuration

      config :ops_center,
        reconciler_mode: :shadow,
        reconciler_actuator: OpsCenter.ControlPlane.Reconciler.Actuators.Noop

  Modes: `:shadow` | `:authoritative`. Default `:shadow`.

  ## Implementing a real actuator

  A Fusebox-backed actuator lives in this module's siblings. It will
  RPC `Fusebox.apply_version/4` (or whatever the eventual primitive is
  called) and translate the result. Until the build pipeline rewrite
  produces real artifacts, every actuator implementation should treat
  missing `BuildArtifact.present_on_servers` membership as
  `{:error, :artifact_not_present}` so we never start a VM with an
  artifact that isn't on disk.

  See `docs/future-architecture.md`.
  """

  alias OpsCenter.ControlPlane.Reconciler.Decision

  @typedoc """
  Context passed to every actuator callback.

    * `project` — the `OpsCenter.Domain.Project` row.
    * `server` — the `OpsCenter.Domain.Server` row.
    * `intent` — the current `OpsCenter.Domain.ProjectIntent`.
    * `replica` — the current `OpsCenter.Domain.ReplicaState` (may be nil).
    * `artifact` — the matching `OpsCenter.Domain.BuildArtifact` (must be
      `:ready` for `apply_version/2`).
    * `decision` — the `Reconciler.Decision` that triggered the call.
  """
  @type ctx :: %{
          project: struct(),
          server: struct(),
          intent: struct(),
          replica: struct() | nil,
          artifact: struct() | nil,
          decision: Decision.t()
        }

  @typedoc "Outcome an actuator returns to the Loop."
  @type outcome :: :ok | {:error, term()}

  @doc """
  Apply the desired artifact version to a replica. Implementations
  should be **synchronous** from the caller's perspective — return
  `:ok` only after the new VM is actually serving the new version, or
  `{:error, reason}` after a deterministic timeout.

  Implementations must be **idempotent**: calling twice for the same
  intent + replica + artifact must converge to the same result.
  """
  @callback apply_version(ctx) :: outcome

  @doc """
  Apply the desired config (env file regen + VM restart) without
  rebuilding. Same idempotency guarantee as `apply_version/1`.
  """
  @callback apply_config(ctx) :: outcome

  @doc """
  Phased VM swap (manifest §3.4.1) — phase 1: start a new VM at
  `intent.desired_version` beside any existing VM. The reconciler
  drives this one phase per tick.
  """
  @callback swap_start_new(ctx) :: outcome

  @doc """
  Phased VM swap — phase 2: probe `/health` on the new VM exactly
  once. The reconciler advances `swap_phase` to `:swap_wait_haproxy`
  on `:ok` and to `:swap_rollback` on `{:error, _}`.
  """
  @callback swap_health_check_new(ctx) :: outcome

  @doc """
  Phased VM swap — phase 3: update HAProxy on the target server to point
  at the new VM's backend IP. Returns `:ok` only after confirming the
  update succeeded. The reconciler blocks in `swap_wait_haproxy` until
  this succeeds — so the old VM stays alive if HAProxy cannot be updated
  (unlike the old passive timer which always advanced after 30s).

  If the Fusebox node does not yet implement the underlying RPC, the
  actuator should return `:ok` with a warning so upgrades are
  backwards-compatible during the transition window.
  """
  @callback swap_haproxy_converge(ctx) :: outcome

  @doc """
  Phased VM swap — phase 5: stop the OLD VM (or, in the rollback
  branch, the NEW VM). Idempotent: stopping a missing VM returns
  `:ok`.
  """
  @callback swap_reap(ctx, target_hash :: String.t()) :: outcome

  @optional_callbacks swap_start_new: 1,
                      swap_health_check_new: 1,
                      swap_haproxy_converge: 1,
                      swap_reap: 2

  @doc """
  Read the configured actuator module. Returns the configured value
  or the Noop default.
  """
  def configured do
    Application.get_env(
      :ops_center,
      :reconciler_actuator,
      OpsCenter.ControlPlane.Reconciler.Actuators.Noop
    )
  end

  @doc """
  Read the configured mode. `:shadow` (default) or `:authoritative`.
  """
  def mode do
    Application.get_env(:ops_center, :reconciler_mode, :shadow)
  end

  @doc """
  B-396 (manifest §1.7 / §5.1 #32c): the placement-UNPLACE mode — a dedicated
  off-switch for the one destructive new action (drain + stop a VM whose
  placement was removed), separate from the global `mode/0`. Default `:shadow`.

  Even when the global reconciler is `:authoritative`, `:unplace` only stops a VM
  when this is ALSO `:authoritative` — so removal stays visible-but-inert on
  `/drift` until an operator explicitly enables it (visibility before action,
  §1.6; off-switch for a self-correcting feature). Mirrors the per-subsystem
  `HAPROXY_DERIVER_MODE` precedent.

      config :ops_center, :placement_unplace_mode, :shadow
  """
  def placement_unplace_mode do
    Application.get_env(:ops_center, :placement_unplace_mode, :shadow)
  end

  @doc "True when both the global mode AND the unplace mode are `:authoritative`."
  def unplace_authoritative? do
    mode() == :authoritative and placement_unplace_mode() == :authoritative
  end

  @doc """
  Verdict-driven recreate mode (B-610). Default `:shadow`. The reconciler emits
  `:recreate_app_verdict` (observe-only) when the in-VM verdict (B-608/B-618)
  reports a sustained app-side wedge on an otherwise-converged replica; actuation
  stays inert until an operator sets BOTH the global mode AND this to
  `:authoritative` — the same off-switch discipline as `:unplace` (§1.6). Mirrors
  the `HAPROXY_DERIVER_MODE` / `PLACEMENT_UNPLACE_MODE` precedent.

      config :ops_center, :verdict_recreate_mode, :shadow
  """
  def verdict_recreate_mode do
    Application.get_env(:ops_center, :verdict_recreate_mode, :shadow)
  end

  @doc "True when both the global mode AND the verdict-recreate mode are `:authoritative`."
  def verdict_recreate_authoritative? do
    mode() == :authoritative and verdict_recreate_mode() == :authoritative
  end

  @doc """
  App-dead recreate mode (B-337/B-654). Unlike `:unplace`/`:recreate_app_verdict`,
  `:recreate_app_dead` historically had NO independent gate — it acted purely on the
  global mode. B-654 gives it its own off-switch so the destructive "stop a
  kernel-up VM whose app looks dead" action can be silenced at runtime without a
  deploy (the 2026-07-19 a build host incident needed exactly this). Default
  `:authoritative` — behavior is unchanged until an operator flips it.

      config :ops_center, :app_dead_recreate_mode, :shadow
  """
  def app_dead_recreate_mode do
    Application.get_env(:ops_center, :app_dead_recreate_mode, :authoritative)
  end

  @doc "True when both the global mode AND the app-dead-recreate mode are `:authoritative`."
  def app_dead_recreate_authoritative? do
    mode() == :authoritative and app_dead_recreate_mode() == :authoritative
  end
end

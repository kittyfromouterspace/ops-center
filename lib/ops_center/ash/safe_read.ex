defmodule OpsCenter.Ash.SafeRead do
  @moduledoc """
  Crash-proof wrappers around `Ash.read` / `Ash.read_one` / `Ash.get` /
  `Ash.read_first`.

  Every DB read in the control plane should go through one of these
  wrappers. The contract is simple: any error (DB pool exhaustion,
  PgBouncer blip, Patroni leader switchover, Postgres planning timeout,
  network partition) surfaces as `{:error, reason}` instead of raising.
  Callers degrade gracefully instead of crashing.

  ## Why this exists

  The 2026-05-03 cascade started with a single `Ash.read` raising on
  a transient pool error inside `Reconciler.Loop`. The supervisor
  restart re-fired `:reevaluate_all`, which crashed identically,
  which self-DDoSed Patroni at 1000+ requests/second.

  Manifest §1.5 (self-healing): a control loop that crashes on
  transient errors is the opposite of self-healing. Playbook P7:
  the control loop must be the slowest moving part. Playbook A1:
  no "just retry forever" — bounded, observable, with surface
  signal.

  ## When to use

  - **Always** in control-plane callsites (Reconciler.Loop,
    HAProxyDeriver, SyncIntent, ConfigHash, TokenLifecycle, etc.).
  - **Always** in DriftLive (operator escape hatch must work during
    incidents — see Playbook P8).
  - **Usually** in other LiveViews — a partial table beats a 500.
  - **Probably not** in unit tests that want a hard failure on
    misuse (call `Ash.read/1` directly).

  ## Opts passthrough

  This module is a thin wrapper. Opts are passed through to Ash
  unchanged — no defaults, no surprises. If the caller wants
  `authorize?: false`, they pass it; if they want `actor: socket.assigns.current_user`,
  they pass that. The wrapper only changes failure behavior, never
  semantics.

  ### B-011: `:repo` option

    Pass `repo: OpsCenter.ControlPlaneRepo` to route the query through
    the control-plane pool via `put_dynamic_repo/1`. Falls back to the
    default (main `OpsCenter.Repo`) when omitted — safe for callers
    that don't know about the two-pool split.

    No-op when `config :ops_center, :control_plane_pool` is `false`
    (test environment) — queries stay on the main repo's sandbox.

  ### B-1466 (OTP-02): correct dynamic-repo bracketing

  All wrappers share `with_dynamic_repo/2`: the caller's prior
  dynamic repo is captured on ENTRY and restored EXACTLY in the
  `after` — never unconditionally reset to `OpsCenter.Repo`. A nested
  SafeRead can no longer change process-local routing behind a caller
  that had already routed the repo elsewhere, and restoration does not
  depend on a second runtime flag lookup.

  ## When NOT to use

  If you genuinely want a crash on a transient error (e.g., a one-shot
  setup script), use `Ash.read!/1` directly with a comment explaining
  why.

  ## Callers (audit target — Backlog B-006)

  Every callsite in `lib/ops_center/control_plane/*` should be one of:
    OpsCenter.Ash.SafeRead.read(...)
    OpsCenter.Ash.SafeRead.read_one(...)

  Callsites still using `Ash.read/1` or `Ash.read!/1` directly are
  candidate regressions; flag in review.
  """

  require Logger

  @doc """
  Crash-proof `Ash.read`.

  Returns `{:ok, results}` on success, `{:error, reason}` on any DB
  error (including raises). Never raises; never throws.
  """
  @spec read(Ash.Query.t() | module(), keyword()) ::
          {:ok, list(struct())} | {:error, term()}
  def read(query_or_module, opts \\ []) do
    {maybe_repo, opts} = Keyword.pop(opts, :repo)

    with_dynamic_repo(maybe_repo && use_dynamic_repo?() && maybe_repo, fn ->
      try do
        Ash.read(query_or_module, opts)
      rescue
        e ->
          Logger.warning("SafeRead.read raised: #{Exception.message(e)}")
          {:error, {:read_raised, Exception.message(e)}}
      catch
        kind, reason ->
          Logger.warning("SafeRead.read threw #{inspect(kind)}: #{inspect(reason)}")
          {:error, {:read_threw, kind, reason}}
      end
    end)
  end

  @doc """
  Crash-proof `Ash.read_one`.

  Returns `{:ok, struct_or_nil}` on success, `{:error, reason}` on any
  DB error.
  """
  @spec read_one(Ash.Query.t() | module(), keyword()) ::
          {:ok, struct() | nil} | {:error, term()}
  def read_one(query_or_module, opts \\ []) do
    {maybe_repo, opts} = Keyword.pop(opts, :repo)

    with_dynamic_repo(maybe_repo && use_dynamic_repo?() && maybe_repo, fn ->
      try do
        Ash.read_one(query_or_module, opts)
      rescue
        e ->
          Logger.warning("SafeRead.read_one raised: #{Exception.message(e)}")
          {:error, {:read_one_raised, Exception.message(e)}}
      catch
        kind, reason ->
          Logger.warning("SafeRead.read_one threw #{inspect(kind)}: #{inspect(reason)}")
          {:error, {:read_one_threw, kind, reason}}
      end
    end)
  end

  @doc """
  Crash-proof `Ash.get`.

  Returns `{:ok, struct_or_nil}` on success, `{:error, reason}` on any
  DB error (including transient connection failures). Never raises;
  never throws.

  Same semantics as `Ash.get/3` — passes opts through unchanged.
  """
  @spec get(module(), term(), keyword()) :: {:ok, struct() | nil} | {:error, term()}
  def get(resource, id, opts \\ []) do
    {maybe_repo, opts} = Keyword.pop(opts, :repo)

    with_dynamic_repo(maybe_repo && use_dynamic_repo?() && maybe_repo, fn ->
      try do
        Ash.get(resource, id, opts)
      rescue
        e ->
          Logger.warning("SafeRead.get raised: #{Exception.message(e)}")
          {:error, {:get_raised, Exception.message(e)}}
      catch
        kind, reason ->
          Logger.warning("SafeRead.get threw #{inspect(kind)}: #{inspect(reason)}")
          {:error, {:get_threw, kind, reason}}
      end
    end)
  end

  @doc """
  Crash-proof `Ash.read_first`.

  Returns `{:ok, struct_or_nil}` on success, `{:error, reason}` on any
  DB error.
  """
  @spec read_first(Ash.Query.t() | module(), keyword()) ::
          {:ok, struct() | nil} | {:error, term()}
  def read_first(query_or_module, opts \\ []) do
    {maybe_repo, opts} = Keyword.pop(opts, :repo)

    with_dynamic_repo(maybe_repo && use_dynamic_repo?() && maybe_repo, fn ->
      try do
        Ash.read_first(query_or_module, opts)
      rescue
        e ->
          Logger.warning("SafeRead.read_first raised: #{Exception.message(e)}")
          {:error, {:read_first_raised, Exception.message(e)}}
      catch
        kind, reason ->
          Logger.warning("SafeRead.read_first threw #{inspect(kind)}: #{inspect(reason)}")
          {:error, {:read_first_threw, kind, reason}}
      end
    end)
  end

  # B-1466 (OTP-02): bracket the dynamic-repo swap correctly. The caller's
  # prior dynamic repo is captured on ENTRY and restored EXACTLY — the old
  # `after` blocks unconditionally restored OpsCenter.Repo, so a nested
  # SafeRead inside a caller that had already routed OpsCenter.Repo elsewhere
  # silently changed process-local routing for every subsequent query, and
  # the restoration depended on a second runtime flag lookup. `nil`/`false`
  # repo (no swap requested, or the pool flag off) runs the fun unwrapped.
  defp with_dynamic_repo(repo, fun) when is_atom(repo) and repo != false and repo != nil do
    prior = OpsCenter.Repo.get_dynamic_repo()

    try do
      OpsCenter.Repo.put_dynamic_repo(repo)
      fun.()
    after
      OpsCenter.Repo.put_dynamic_repo(prior)
    end
  end

  defp with_dynamic_repo(_no_swap, fun), do: fun.()

  # B-011: skip the dynamic repo swap when the control-plane pool
  # is disabled (test environment).
  defp use_dynamic_repo?, do: Application.get_env(:ops_center, :control_plane_pool, true)
end

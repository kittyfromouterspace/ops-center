defmodule OpsCenter.Monitoring.Rules.RecreateSuppressed do
  @moduledoc """
  B-978: the `recreate_app_dead` self-heal wanted to stop VMs on a host and was
  **refused**, repeatedly.

  ## Why this exists

  `recreate_app_dead` (B-337) reads an absent in-VM heartbeat as a dead app. That
  inference is only sound while the control plane can actually hear the app —
  and fusebox posts every host's telemetry and heartbeats through that host's own
  `be_ops_center` backend. Kill that one backend and every application on the
  host goes silent at once. The control plane then reads silence as death and
  starts stopping healthy VMs, and each replacement posts through the same dead
  edge, so the condition never clears. On 2026-08-07 that stopped all six
  projects on a compute host in twenty seconds and recreated `coding_agent` four times;
  the same loop ran on 2026-06-25 and 2026-06-29.

  B-978 added two holds in `Reconciler.Loop`:

    * `:await_reporting_path` — the host's control-plane edge has zero healthy
      backends, so an absent heartbeat is `:unknown`, not `:dead` (manifest
      §1.6, visibility before action).
    * `:await_recreate_breaker` — more recreates were dispatched on this host
      inside the window than any real fault produces, so the breaker opened.

  B-982 added a third, which is the same story told from the host's side:

    * `:await_app_attested` — the guest's heartbeat is stale, but `fusebox`
      probed the VM directly on the fc-bridge and the app ANSWERED. The app is
      serving; what is broken is the path its heartbeat travels. Unlike the two
      above this needs no HAProxy read, so it fires on several hosts too,
      where `:await_reporting_path` is permanently `:unknown` and fails open.

  All three are *correct* refusals. None is a resolution. A hold means the
  self-heal is off for that host while something the reconciler cannot fix is
  wrong with it — a dead edge, a lying swap gate (B-977), or a genuine
  host-level failure taking several apps down at once. Silence here would trade
  a VM-stopping storm for an invisible outage, which is not an improvement.

  ## Detection

  One finding per host with at least #{3} suppressed-recreate decisions inside
  the window. A single hold is ordinary — the gates are evaluated every tick and
  self-clear as soon as the edge recovers — so the rule requires a sustained
  pattern.

  Severity escalates to `:critical` when any hold was the circuit breaker
  (`:await_recreate_breaker`): that one only opens after recreates were actually
  dispatched, so by then VMs on the host have already been stopped.

  ## Scope

  Cross-project, per host (`scope_key` is the server name). Evaluated on the
  cross-project `MonitoringTick`.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "The control-plane edge itself is suspect."}

  # The decisions B-978 and B-982 emit when they decline to recreate.
  @suppressed [:await_reporting_path, :await_recreate_breaker, :await_app_attested]

  # The breaker's own window is 600s; look a little wider so a burst that
  # straddles a tick boundary is still one story.
  @window_seconds 900

  # A single hold is normal (the gate re-evaluates every tick and self-clears).
  # Three inside the window is a host that is not recovering on its own.
  @min_holds 3

  @shadow_until ~U[2026-08-21 00:00:00Z]

  @impl true
  def runbook_path, do: "recreate-suppressed.md"

  @impl true
  def route, do: :page

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def remediation_hint do
    "The reconciler is refusing to recreate app-dead VMs on this host. Check the host's " <>
      "control-plane edge FIRST — `haproxy_backends` for `be_ops_center` on that server, not the " <>
      "on-disk haproxy.cfg (it is not the live truth). Zero healthy backends there means the host " <>
      "cannot report ANY app's liveness, so the app-dead readings are meaningless. See " <>
      "recreate-suppressed.md."
  end

  @impl true
  def evaluate do
    now = DateTime.utc_now()
    cutoff = DateTime.shift(now, second: -@window_seconds)

    query =
      ReconcilerDecision
      |> Ash.Query.new()
      |> Ash.Query.filter(decision in ^@suppressed and inserted_at > ^cutoff)

    case safe_read(query) do
      {:ok, rows} -> findings(rows, server_names(), now)
      _ -> []
    end
  end

  @doc """
  Pure decision core: one finding per host with `@min_holds` or more suppressed
  recreates in `rows`. `names` maps `server_id` to a display name. Split from
  `evaluate/0` so it is unit-testable without a database.
  """
  @spec findings([map()], %{optional(String.t()) => String.t()}, DateTime.t()) :: [Finding.t()]
  def findings(rows, names, %DateTime{} = now) do
    rows
    |> Enum.group_by(& &1.server_id)
    |> Enum.filter(fn {_server_id, group} -> length(group) >= @min_holds end)
    |> Enum.map(fn {server_id, group} -> build_finding(server_id, group, names, now) end)
    |> Enum.sort_by(& &1.scope_key)
  end

  defp build_finding(server_id, group, names, now) do
    name = Map.get(names, server_id) || "server:#{server_id}"
    breaker? = Enum.any?(group, &(&1.decision == :await_recreate_breaker))
    edge? = Enum.any?(group, &(&1.decision == :await_reporting_path))
    # B-982: the strongest of the three signals — not "we can't tell", but "we
    # asked the app directly and it is serving", i.e. the reporting path is
    # provably the broken thing.
    attested? = Enum.any?(group, &(&1.decision == :await_app_attested))
    projects = group |> Enum.map(& &1.project_id) |> Enum.uniq() |> length()

    %Finding{
      rule_module: __MODULE__,
      scope_key: name,
      severity: if(breaker?, do: :critical, else: :warning),
      message: message(name, length(group), projects, breaker?, edge?, attested?),
      metadata: %{
        "server" => name,
        "server_id" => server_id,
        "holds" => length(group),
        "projects_affected" => projects,
        "breaker_open" => breaker?,
        "reporting_path_down" => edge?,
        "host_attested_app_alive" => attested?,
        "window_s" => @window_seconds,
        "since" => DateTime.shift(now, second: -@window_seconds)
      }
    }
  end

  defp message(name, holds, projects, breaker?, edge?, attested?) do
    cause =
      cond do
        breaker? and edge? ->
          "its control-plane edge has no healthy backend AND the per-host recreate breaker has opened"

        breaker? ->
          "the per-host recreate circuit breaker has opened — VMs were already stopped before it did"

        edge? ->
          "its control-plane edge (be_ops_center) has no healthy backend, so no app on the host " <>
            "can register a heartbeat"

        # Deliberately below the two above: when the edge read or the breaker
        # also fired, THEY name the host-level fault and are the more actionable
        # thing to say. This branch is what you get on a host where no HAProxy
        # read was possible (several hosts) — and it is the most diagnostic
        # message of the four, because it is not an inference.
        attested? ->
          "fusebox probed these VMs directly and their apps ANSWERED, so the missing heartbeats " <>
            "are a broken reporting path on this host, not dead applications"

        true ->
          "the B-978 holds are engaged"
      end

    "#{name}: the reconciler declined #{holds} VM recreate(s) across #{projects} project(s) in the " <>
      "last #{div(@window_seconds, 60)} min because #{cause}. The self-heal is correctly refusing " <>
      "to act on a liveness signal it cannot trust — but the underlying host fault is unresolved " <>
      "and app-dead recovery is off for this host until it is (B-978)."
  end

  defp server_names do
    case safe_read(Server) do
      {:ok, servers} -> Map.new(servers, &{&1.id, &1.name})
      _ -> %{}
    end
  end
end

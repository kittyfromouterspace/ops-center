defmodule OpsCenter.Monitoring.Rules.HostSilent do
  @moduledoc """
  B-1063: **a declared host has stopped reporting on every channel.**

  ## The gap this closes

  On 2026-09-03 a compute host — one of two serving hosts — wedged at ~04:50 in an
  unbounded D-state I/O pile-up (load 1-min climbed 23 → 351 while CPU *fell*
  to 12%). Its host userspace died progressively: `host_facts` froze at 05:15,
  the fusebox heartbeat stopped at 07:02, sshd refused every source, the Erlang
  node went unreachable, and its PostgreSQL replica fell 490 MB behind with an
  inactive replication slot. The box stayed in that state for **3.5 hours**.

  In those 3.5 hours the fleet emitted 124 Discord messages in one hour against
  a 12–20 baseline, and **not one of them said a compute host was gone**. Every rule
  that could have is structurally unable to:

    * `FuseboxPeerUnreachable` — page tier, and could never fire at all: it
      tested `PeerHealth`'s `checked_at`, which is re-stamped on every probe
      (fixed alongside this rule, see `PeerHealth.Status.unreachable_since`).
    * `FuseboxHostHealth` / `FuseboxRpcFailures` — permanently shadowed, because
      `shadow_until` was computed from `DateTime.utc_now()` at call time and so
      receded 30 days on every evaluation (also fixed).
    * `ManagedServiceDown` — deliberately returns `:unknown` for stale facts
      (correctly: judging a frozen row is the B-147 mistake) and its docstring
      defers to "`FuseboxHostHealth` / host-facts-stale territory". That
      territory had no owner.

  So the one thing nobody owned was the simplest: *this host stopped talking.*
  This rule owns it.

  ## Detection

  A host is silent when **both** independent report channels have gone quiet:

    * `HostFact.collected_at` — `Fusebox.HostFactsPump`, ~60s cadence
    * the `fusebox` project's `ReplicaState.last_heartbeat_at` — the host
      daemon's own heartbeat, ~60s cadence

  Both, not either, and that is the deliberate trade. Requiring both means one
  pump breaking on its own is NOT a page (it is drift, and `/drift` shows the
  age); it also means this rule cannot be fooled by the failure mode that makes
  a dead host look alive — guest VMs keep heart-beating from inside a host whose
  userspace is gone, exactly as a compute host's blog/ops_center/app_c replicas did for
  the whole outage. Only the two HOST-daemon channels are consulted.

  On a compute host that would have paged at ~07:12 instead of never. The residual
  gap — `host_facts` froze 1h45m before the heartbeat did, and one dead channel
  alone stays quiet here — is real and deliberately left to a separate
  reporting-staleness rule rather than made loud in a page-tier one.

  ## Scope

  Per server. `scope_key` is the server name.

  ## Which hosts count

  Enrolment is by observation, not by a list: a server is evaluated once it has
  a `HostFact` row at all. A host that has never reported is not silent, it is
  unknown, and a hardcoded roster would be one more thing to forget to update
  when a box is added or retired. Servers the operator has deliberately parked
  (`:offline`, `:maintenance`) are skipped; `:draining` is not — a draining host
  is still expected to report, and going silent mid-drain is exactly when you
  want to know.

  ## Fails closed on read errors

  Any read failure returns `[]`. A rule that can page for the whole fleet must
  never turn "I could not look" into "everything is down".
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Host unreachable: console access."}

  # Both pumps post every ~60s. 10 minutes is deliberately longer than a clean
  # reboot (a compute host's full boot-to-heartbeat on 2026-09-03 was ~3 min), so a
  # planned restart does not page — the M11 anti-pattern of paging for something
  # that is about to fix itself.
  @silent_threshold_seconds 600

  # Operator-parked states. `:draining` is intentionally absent — see moduledoc.
  @parked_statuses [:offline, :maintenance]

  @fusebox_slug "fusebox"

  @impl true
  def runbook_path, do: "host-silent.md"

  @impl true
  def route, do: :page

  @impl true
  def slo_id, do: "F"

  # M12: one observed week in shadow before it pages. Pinned to a literal —
  # a `shadow_until` computed from `utc_now()` is not a window, it is a horizon
  # that recedes forever (the bug this rule's moduledoc describes).
  @impl true
  def shadow_until, do: ~U[2026-09-10 00:00:00Z]

  @impl true
  def remediation_hint do
    "A host has stopped reporting on BOTH host-daemon channels — treat it as " <>
      "down even if its guest VMs still answer HTTP, because guests keep " <>
      "heart-beating from inside a wedged host. Try `ssh` first: a host that " <>
      "refuses every source with `Not allowed at this time` is not a network " <>
      "problem, it is sshd unable to complete sessions (MaxStartups saturated " <>
      "by forks that never finish). Check load-vs-CPU from the last metrics " <>
      "before it went quiet — a climbing load average with FALLING cpu% is an " <>
      "I/O pile-up, not saturation, and does not recover on its own. " <>
      "See runbook host-silent.md."
  end

  @impl true
  def evaluate do
    with {:ok, facts} <- safe_read(HostFact),
         {:ok, servers} <- safe_read(Server),
         {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project) do
      findings(facts, servers, fusebox_heartbeats(replicas, projects))
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core.

  `facts` is the `HostFact` list, `servers` the `Server` list, and
  `heartbeat_by_server_id` maps a server id to the fusebox replica's
  `last_heartbeat_at`. Public so the matrix is testable without a fleet.
  """
  def findings(facts, servers, heartbeat_by_server_id, now \\ DateTime.utc_now()) do
    server_by_name = Map.new(servers, &{&1.name, &1})

    Enum.flat_map(facts, fn fact ->
      server = Map.get(server_by_name, fact.server_name)

      facts_age = age(fact.collected_at, now)
      heartbeat_age = server && age(Map.get(heartbeat_by_server_id, server.id), now)

      cond do
        server == nil ->
          []

        server.status in @parked_statuses ->
          []

        silent?(facts_age) and silent?(heartbeat_age) ->
          [finding(fact.server_name, facts_age, heartbeat_age)]

        true ->
          []
      end
    end)
  end

  # `nil` (never reported on that channel) counts as silent only when the host
  # is enrolled at all, which the HostFact row already established.
  defp silent?(:never), do: true
  defp silent?(seconds) when is_integer(seconds), do: seconds > @silent_threshold_seconds
  defp silent?(_), do: false

  defp age(%DateTime{} = ts, now), do: DateTime.diff(now, ts, :second)
  defp age(nil, _now), do: :never
  defp age(_, _now), do: :never

  defp fusebox_heartbeats(replicas, projects) do
    case Enum.find(projects, &(&1.slug == @fusebox_slug)) do
      nil ->
        %{}

      fusebox ->
        replicas
        |> Enum.filter(&(&1.project_id == fusebox.id))
        |> Map.new(&{&1.server_id, &1.last_heartbeat_at})
    end
  end

  defp finding(server_name, facts_age, heartbeat_age) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: server_name,
      severity: :critical,
      message:
        "Host #{server_name} is silent on every host-daemon channel — " <>
          "host_facts #{describe(facts_age)}, fusebox heartbeat #{describe(heartbeat_age)} " <>
          "(threshold #{@silent_threshold_seconds}s). Its guest VMs may still be " <>
          "serving; the HOST is not reporting.",
      metadata: %{
        "server" => server_name,
        "host_facts_age_s" => numeric(facts_age),
        "fusebox_heartbeat_age_s" => numeric(heartbeat_age),
        "threshold_s" => @silent_threshold_seconds
      }
    }
  end

  defp describe(:never), do: "never reported"
  defp describe(seconds), do: "#{seconds}s stale"

  defp numeric(:never), do: nil
  defp numeric(seconds), do: seconds
end

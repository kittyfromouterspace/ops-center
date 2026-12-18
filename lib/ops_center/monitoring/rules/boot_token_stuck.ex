defmodule OpsCenter.Monitoring.Rules.BootTokenStuck do
  @moduledoc """
  B-069 follow-up: **a VM's first secret bootstrap has been failing for too long.**

  ## Why this exists

  A freshly-started VM bootstraps its secrets by POSTing its boot token
  to OpsCenter; on success the `VmBootToken` row is marked `consumed_at`.
  In normal operation this happens within seconds of boot. `B-069`'s
  `BootTokenRefresher` keeps an *unconsumed* token alive (rotating it) so
  a VM whose first bootstrap is blocked — e.g. the OpsCenter front door is
  down (2026-06-03) — can self-heal once the dependency recovers.

  But self-healing is invisible: a VM can sit unconsumed for a long time
  (outage ongoing) or be genuinely dead (its VM isn't present, so the
  refresher correctly won't touch it) and nothing surfaces it. The
  2026-06-03 trap logged only `run_erl: Erlang closed the connection`
  after the first cycle. Manifest §1.6 — the signal must be visible before
  a human trips over it.

  ## Detection

  An `VmBootToken` that is `status: :active`, still `consumed_at: nil`,
  belongs to the project's **current** `desired_version`, and was first
  issued more than `#{600}s` ago. `inserted_at` is used (not `issued_at`)
  because the refresher rotates `issued_at` on every refresh — `inserted_at`
  reflects when the *VM's* bootstrap first started failing and survives
  rotation. Scoping to `desired_version` avoids firing on a superseded
  deploy's leftover token (its VM is already gone).

  ## Quiet case: in-swap / fresh-boot window (B-132)

  A VM *mid-swap* is, by design, neither healthy nor converged, so the
  B-105 `bootstrapped` exclusion does NOT cover the exact window where the
  token is *expected* to be unconsumed — the VM is still booting toward its
  first secret bootstrap, or it was just reaped by a rolled-back swap. That
  window produced ~140 findings/7d of pure swap noise (a `boot token
  unconsumed for 895s/1627s/3078s` sample is the example_app rollback loop,
  where there was always an open `SwapAttempt`). So we exclude any
  `{project_id, server_name}` with an **open `SwapAttempt`**, or one that
  ended within `#{div(300, 60)}` min — the same in-swap grace
  `SchemaMigrationsLagging` (B-103) uses. Only a token unconsumed past the
  bootstrap window on a VM that is *not* mid-swap is a genuinely stuck
  bootstrap worth a notify.

  ## Scope

  One finding per stuck token; `scope_key` is the `vm_name`. Cross-project
  (`MonitoringTick`, 1-min cadence). Ships in shadow until #{"2026-06-10"},
  then routes `:notify`.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Domain.VmBootToken
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "BootTokenRefresher (B-069) re-issues once the dependency recovers."}

  # In normal operation a token is consumed within seconds of VM boot. 10
  # minutes unconsumed means the first bootstrap is genuinely stuck (or an
  # outage is ongoing) — worth a notify either way.
  @stuck_after_seconds 600

  # B-132: a token is legitimately unconsumed while its VM's swap is in
  # flight or just finished. Suppress for this long after a swap ends (and
  # for the whole open window). Mirrors SchemaMigrationsLagging (B-103).
  @swap_grace_seconds 300

  # B-132: pushed 2026-06-10 → 2026-06-17. The rule fires for every VM's normal
  # boot/swap window (token legitimately unconsumed there) — 140 findings/7d —
  # so flipping to :notify on 06-10 would mean ~20 notifies/day of swap noise.
  # Hold the flip until the in-swap exclusion lands and a quiet week is confirmed.
  @shadow_until ~U[2026-06-17 00:00:00Z]

  @impl true
  def runbook_path, do: "boot-token-stuck.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A VM's first secret bootstrap has not completed. If the OpsCenter front door / a network " <>
      "dependency was down, B-069's BootTokenRefresher self-heals once it recovers — confirm the " <>
      "token consumes. If the VM is not present (dead/crash-looping, so the refresher won't touch " <>
      "it), restart it (`fusebox-ctl stop` → watchdog `:down` → reconciler `swap_start_new`). " <>
      "See runbook boot-token-stuck.md."
  end

  @impl true
  def evaluate do
    with {:ok, tokens} <- safe_read(VmBootToken),
         {:ok, intents} <- safe_read(ProjectIntent),
         {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, servers} <- safe_read(Server) do
      now = DateTime.utc_now()
      desired_by_project = Map.new(intents, &{&1.project_id, &1.desired_version})
      name_by_server = Map.new(servers, &{&1.id, &1.name})
      bootstrapped = bootstrapped_set(replicas, desired_by_project, name_by_server)
      swapping = swapping_pairs(tokens, desired_by_project, bootstrapped, name_by_server, now)
      findings(tokens, desired_by_project, bootstrapped, swapping, now)
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core: one finding per **genuinely-stuck** VM — an active,
  unconsumed token belonging to its project's current `desired_version`,
  first issued > `#{@stuck_after_seconds}s` ago, whose VM is NOT already
  healthy-and-converged.

  B-105: the exclusion is the fix for ~90 findings/tick of self-inflicted
  spam. B-069/B-091's `BootTokenRefresher` deliberately keeps an
  *unconsumed* token alive on VMs that already bootstrapped (the reseal
  path), so a healthy VM running its `desired_version` perpetually carries
  an aging unconsumed token — that is self-healing working, not a stuck
  bootstrap. Only flag a token whose replica is NOT (`health: :ok` AND
  `observed_version == desired`). And `uniq_by(:vm_name)` collapses the
  several unconsumed rows the refresher accumulates per VM into one finding.

  B-132: `swapping` additionally excludes any `{project_id, server_name}`
  whose VM is mid-swap (the token is legitimately unconsumed there).

  `bootstrapped` and `swapping` are MapSets of `{project_id, server_name}`
  (healthy+converged, and in-swap, respectively). Split from `evaluate/0`
  so it is unit-testable without a database.
  """
  @spec findings(
          [struct()],
          %{optional(any()) => String.t()},
          MapSet.t(),
          MapSet.t(),
          DateTime.t()
        ) ::
          [Finding.t()]
  def findings(tokens, desired_by_project, bootstrapped, swapping, %DateTime{} = now) do
    tokens
    |> Enum.filter(&stuck?(&1, desired_by_project, bootstrapped, swapping, now))
    |> Enum.uniq_by(& &1.vm_name)
    |> Enum.map(&build_finding(&1, now))
  end

  # VMs that are serving healthy AND running their project's desired
  # version — an unconsumed token on these is the refresher's reseal path,
  # not a stuck bootstrap (B-105).
  defp bootstrapped_set(replicas, desired_by_project, name_by_server) do
    for r <- replicas,
        r.health == :ok,
        desired = Map.get(desired_by_project, r.project_id),
        not is_nil(desired),
        r.observed_version == desired,
        name = Map.get(name_by_server, r.server_id),
        not is_nil(name),
        into: MapSet.new() do
      {r.project_id, name}
    end
  end

  defp stuck?(token, desired_by_project, bootstrapped, swapping, now) do
    base_stuck?(token, desired_by_project, bootstrapped, now) and
      not MapSet.member?(swapping, {token.project_id, token.server_name})
  end

  defp base_stuck?(token, desired_by_project, bootstrapped, now) do
    token.status == :active and
      is_nil(token.consumed_at) and
      token.artifact_hash == Map.get(desired_by_project, token.project_id) and
      first_issued_age(token, now) > @stuck_after_seconds and
      not MapSet.member?(bootstrapped, {token.project_id, token.server_name})
  end

  # {project_id, server_name} pairs whose VM is mid-swap — an open
  # SwapAttempt, or one that ended within @swap_grace_seconds. Only the
  # projects with an otherwise-stuck token are queried, so the read stays
  # tiny (mirrors SchemaMigrationsLagging.recent_swap_pairs/2, B-103).
  defp swapping_pairs(tokens, desired_by_project, bootstrapped, name_by_server, now) do
    tokens
    |> Enum.filter(&base_stuck?(&1, desired_by_project, bootstrapped, now))
    |> Enum.map(& &1.project_id)
    |> Enum.uniq()
    |> query_swapping_pairs(name_by_server, now)
  end

  defp query_swapping_pairs([], _name_by_server, _now), do: MapSet.new()

  defp query_swapping_pairs(project_ids, name_by_server, now) do
    cutoff = DateTime.shift(now, second: -@swap_grace_seconds)

    query =
      Ash.Query.filter(
        SwapAttempt,
        project_id in ^project_ids and (is_nil(ended_at) or ended_at > ^cutoff)
      )

    case safe_read(query) do
      {:ok, attempts} ->
        for attempt <- attempts,
            name = Map.get(name_by_server, attempt.server_id),
            not is_nil(name),
            into: MapSet.new() do
          {attempt.project_id, name}
        end

      _ ->
        MapSet.new()
    end
  end

  defp first_issued_age(%{inserted_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second)

  defp first_issued_age(_, _now), do: 0

  defp build_finding(token, now) do
    age = first_issued_age(token, now)

    %Finding{
      rule_module: __MODULE__,
      scope_key: token.vm_name,
      severity: :warning,
      message:
        "boot token unconsumed for #{age}s on #{token.slug}/#{token.server_name} " <>
          "(vm #{token.vm_name}) — first secret bootstrap has not completed; the VM cannot " <>
          "get its secrets and is not self-healing.",
      metadata: %{
        "slug" => token.slug,
        "server" => token.server_name,
        "vm_name" => token.vm_name,
        "artifact_hash" => token.artifact_hash,
        "unconsumed_age_s" => age
      }
    }
  end
end

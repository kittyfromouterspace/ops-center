defmodule OpsCenter.Monitoring do
  @moduledoc """
  Tier 1+2 alert-driven monitoring (per `docs/alert-driven-monitoring-proposal.md`).

  Three pieces work together:

  1. **`OpsCenter.Monitoring.Rule` behaviour** — every alert is a module
     implementing `evaluate/0` (returns findings) and `runbook_path/0`
     (returns a relative path under `infrastructure/runbooks/`). The
     runbook coupling is enforced at boot in dev/test (raises on missing)
     and logged at `:critical` in prod (manifest §1.6: visibility before
     action — a missing runbook is itself drift, not a fail-stop).
  2. **`OpsCenter.Monitoring.Registry`** — list of registered rule
     modules. At application start it validates each rule's runbook
     exists.
  3. **`OpsCenter.Jobs.MonitoringTick`** — Oban worker, every minute,
       calls `evaluate_all/0` and dispatches findings via
       `OpsCenter.Domain.Alert` upsert/resolve infrastructure (Discord
       notify, cooldown, dedupe, recovery are all handled here).

  ## Tier 2 additions

  - Alert suppression / acknowledge (§9.2)
  - Incident draft automation (§9.4)
  - Recovery suppression for <60s false positives (§9.6)
  - Rich alert payload with recent decisions (§9.1)
  """

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.Agent.MobilePush
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.AlertNotification
  alias OpsCenter.Domain.AlertSuppression
  alias OpsCenter.Domain.MaintenanceWindow
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Insight.SituationNotifier
  alias OpsCenter.Monitoring.Attribution
  alias OpsCenter.Monitoring.Category
  alias OpsCenter.Monitoring.EnvironmentPolicy
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.SliWindow
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query
  require Logger

  @default_cooldown_minutes 30
  @default_self_heal_grace_minutes 5
  @default_rule_timeout_ms 15_000
  @rule_max_concurrency 8

  @doc """
  Run every registered rule and return the flattened list of findings.

  Each rule is wrapped — a rule that crashes does NOT stop the others
  from evaluating. (Same lesson as Reconciler.Loop: never let one
  failure mode take down the whole thing.)
  """
  @spec evaluate_all() :: [Finding.t()]
  def evaluate_all do
    evaluate_rules(Registry.rules())
  end

  @doc """
  `evaluate_all/0` + the skipped-rule set. See `evaluate_rules_with_skips/2`.
  """
  @spec evaluate_all_with_skips() :: {[Finding.t()], [module()]}
  def evaluate_all_with_skips do
    evaluate_rules_with_skips(Registry.rules())
  end

  @doc """
  Evaluate only cross-project / platform-level rules.

  Used by `MonitoringTick` — per-project rules are now handled
  reactively by `ProjectMonitor` (B-023).
  """
  @spec evaluate_cross_project() :: [Finding.t()]
  def evaluate_cross_project do
    evaluate_rules(Registry.cross_project_rules())
  end

  @doc """
  `evaluate_cross_project/0` + the skipped-rule set. See `evaluate_rules_with_skips/2`.
  """
  @spec evaluate_cross_project_with_skips() :: {[Finding.t()], [module()]}
  def evaluate_cross_project_with_skips do
    evaluate_rules_with_skips(Registry.cross_project_rules())
  end

  @doc """
  Evaluate per-project rules scoped to a single project.

  Used by `ProjectMonitor` on telemetry events. Only the per-project
  rules fire; findings are already scoped to this project.
  """
  @spec evaluate_for_project(String.t(), String.t()) :: [Finding.t()]
  def evaluate_for_project(_project_id, project_slug) do
    Registry.per_project_rules()
    |> evaluate_rules()
    |> Enum.filter(fn %Finding{metadata: meta} ->
      Map.get(meta, "project_slug") == project_slug
    end)
  end

  @doc """
  Evaluate rules concurrently, each under a hard time budget (B-447).

  A rule whose `evaluate/0` blocks past the budget is killed and replaced
  by a `Rules.RuleEvaluateTimeout` finding — a hanging rule must cost its
  own budget, never the whole tick. The `rescue`/`catch` in
  `safe_evaluate/1` guards crashes, but a hang is not a crash: before
  this, one rule blocking forever (DiskHigh's unbounded metrics read)
  silently stopped ALL alert evaluation, resolution, and notification
  for a week.

  Options:

    * `:timeout_ms` — per-rule budget. Defaults to
      `config :ops_center, :rule_evaluate_timeout_ms` (15s).
  """
  @spec evaluate_rules([module()], keyword()) :: [Finding.t()]
  def evaluate_rules(rules, opts \\ []) do
    {findings, _skipped} = evaluate_rules_with_skips(rules, opts)
    findings
  end

  @doc """
  Like `evaluate_rules/2` but also reports which rules could NOT evaluate.

  Returns `{findings, skipped_modules}` — `skipped_modules` are the rules
  that crashed, threw, or were killed by the per-rule timeout. Callers that
  RESOLVE alerts (`MonitoringTick` via `dispatch/2`) MUST pass this list as
  `skip_resolution_for:` — a rule that could not evaluate must not have its
  alerts resolved by absence.

  Why this exists (observed 2026-08-27 08:43): a post-swap boot tick ran
  with the DB pool not fully ready; every rule evaluated to `[]` and
  `dispatch/1` resolved ALL active alerts, which re-fired one minute later —
  a fleet-wide resolve/refire flap plus a recovery notification for every
  alert. Fleet memory names the principle: *absence of evidence is not
  evidence of absence* — an empty evaluation from a broken probe means
  "unknown", never "clear".
  """
  @spec evaluate_rules_with_skips([module()], keyword()) :: {[Finding.t()], [module()]}
  def evaluate_rules_with_skips(rules, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, rule_timeout_ms())

    {findings, skipped} =
      OpsCenter.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(rules, &safe_evaluate/1,
        max_concurrency: @rule_max_concurrency,
        ordered: true,
        timeout: timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip(rules)
      |> Enum.reduce({[], []}, fn
        {{:ok, {:findings, rule_findings}}, _rule_module}, {fs, sk} ->
          {fs ++ rule_findings, sk}

        {{:ok, :skipped}, rule_module}, {fs, sk} ->
          {fs, [rule_module | sk]}

        {{:exit, :timeout}, rule_module}, {fs, sk} ->
          Logger.warning("Monitoring: #{inspect(rule_module)}.evaluate/0 exceeded #{timeout_ms}ms and was killed (B-447)")

          # The timeout finding keeps the gap VISIBLE, and the module is
          # skipped so its own alerts are not resolved by absence while it
          # cannot speak.
          {[timeout_finding(rule_module, timeout_ms) | fs], [rule_module | sk]}

        {{:exit, reason}, rule_module}, {fs, sk} ->
          Logger.warning("Monitoring: #{inspect(rule_module)} exited: #{inspect(reason)}")
          {fs, [rule_module | sk]}
      end)

    {Enum.reverse(findings), Enum.reverse(skipped)}
  end

  defp timeout_finding(rule_module, timeout_ms) do
    %Finding{
      rule_module: OpsCenter.Monitoring.Rules.RuleEvaluateTimeout,
      scope_key: short_name(rule_module),
      severity: :warning,
      message:
        "Monitoring rule #{inspect(rule_module)} did not return within #{timeout_ms}ms and was killed — " <>
          "the conditions it watches are NOT being evaluated",
      metadata: %{"rule" => inspect(rule_module), "timeout_ms" => timeout_ms}
    }
  end

  defp rule_timeout_ms do
    Application.get_env(:ops_center, :rule_evaluate_timeout_ms, @default_rule_timeout_ms)
  end

  defp safe_evaluate(rule_module) do
    case rule_module.evaluate() do
      findings when is_list(findings) -> {:findings, findings}
    end
  rescue
    e ->
      Logger.warning("Monitoring: #{inspect(rule_module)} crashed: #{Exception.message(e)}")

      :skipped
  catch
    kind, reason ->
      Logger.warning("Monitoring: #{inspect(rule_module)} threw #{kind} #{inspect(reason)}")

      :skipped
  end

  @doc """
  Full dispatch tick: upserts new findings and resolves alerts that are
  no longer firing. Used by `MonitoringTick` which evaluates ALL rules.

  ## `skip_resolution_for` (2026-08-27 flap fix)

  Rules that could not evaluate (crashed, threw, timed out) land here via
  `evaluate_*_with_skips`. Their active alerts are left UNTOUCHED — neither
  re-upserted nor resolved — because "my probe is broken" must never read
  as "everything this probe watches is fine". Without this, a post-swap
  boot tick with the DB pool not ready resolved every active alert
  fleet-wide and re-fired them a minute later.
  """
  @spec dispatch([Finding.t()], keyword()) :: :ok
  def dispatch(findings, opts \\ []) do
    skip_resolution_for = Keyword.get(opts, :skip_resolution_for, [])
    active = safe_active_alerts()
    active_by_key = Map.new(active, fn a -> {{a.service_name, a.alert_type}, a} end)
    finding_keys = MapSet.new(findings, &finding_key/1)
    attribution = attribution_context(findings, active)

    Enum.each(findings, fn f ->
      if not suppressed?(f) do
        upsert_finding(f, Map.get(active_by_key, finding_key(f)), attribution)
      end
    end)

    Enum.each(active, fn alert ->
      key = {alert.service_name, alert.alert_type}

      cond do
        not monitoring_managed?(alert) -> :skip
        rule_skipped?(alert, skip_resolution_for) -> :skip
        MapSet.member?(finding_keys, key) -> :still_firing
        true -> resolve(alert)
      end
    end)

    age_out_event_alerts(active, finding_keys, skip_resolution_for)

    :ok
  end

  # An alert whose rule could not evaluate this tick. Resolution by absence
  # is suppressed for it — see dispatch/2.
  defp rule_skipped?(%{metadata: %{"rule_module" => rule_module_str}}, skip_resolution_for)
       when is_binary(rule_module_str) do
    String.to_existing_atom(rule_module_str) in skip_resolution_for
  rescue
    ArgumentError -> false
  end

  defp rule_skipped?(_alert, _skip_resolution_for), do: false

  # B-1062: close alerts that describe an INSTANT rather than a state.
  #
  # The sweep above resolves an alert when its rule stops returning the finding.
  # An event-sourced rule never returns findings at all — they are submitted
  # out-of-band when something happens — so it can only ever open an alert, and
  # the row stays active for as long as the fleet runs. Four `host_security_warning`
  # rows from one operator's `grep /etc/sudoers` on 2026-08-10 were still active
  # 23 h later, and were half the active-alert queue.
  #
  # `updated_at` is the last time an event for this scope arrived (every
  # recurrence re-upserts through `upsert_finding/2`), so it is the right clock:
  # a repeating event holds its alert open indefinitely and only genuine silence
  # ages one out.
  #
  # Resolved WITHOUT a recovery notification. An alert nobody needed to act on,
  # closing because nothing else happened, must not announce itself — M11,
  # "recovery messages louder than the original".
  defp age_out_event_alerts(active, finding_keys, skip_resolution_for) do
    now = DateTime.utc_now()

    Enum.each(active, fn alert ->
      still_firing? = MapSet.member?(finding_keys, {alert.service_name, alert.alert_type})

      cond do
        still_firing? ->
          :keep

        rule_skipped?(alert, skip_resolution_for) ->
          :keep

        true ->
          case aged_out?(alert, now) do
            {:aged_out, ttl_ms} ->
              Logger.info(
                "Monitoring: aging out #{alert.alert_type}/#{alert.service_name} — no further event " <>
                  "in #{div(ttl_ms, 60_000)}min (B-1062)"
              )

              resolve(alert, notify?: false)

            _ ->
              :keep
          end
      end
    end)
  end

  @doc """
  Pure decision core for B-1062 (public for testing): has this alert's rule
  declared an event TTL, and has that TTL elapsed since the last event?

  Returns `{:aged_out, ttl_ms}` or `:keep`. Everything that is not positively
  aged out is kept — an alert with no TTL, an unknown rule module, or a missing
  `updated_at` all mean "not my business", never "close it".
  """
  @spec aged_out?(map(), DateTime.t()) :: {:aged_out, pos_integer()} | :keep
  def aged_out?(alert, now) do
    with {:ok, ttl_ms} <- event_ttl_for(alert),
         %DateTime{} = last_event <- Map.get(alert, :updated_at),
         true <- DateTime.diff(now, last_event, :millisecond) > ttl_ms do
      {:aged_out, ttl_ms}
    else
      _ -> :keep
    end
  end

  # The rule module named in the alert's own metadata, if it declares a TTL.
  # Deliberately not gated on `monitoring_managed?/1`: an event-sourced rule is
  # typically absent from the Registry (that is WHY the dispatch sweep cannot
  # close it), so requiring registry membership here would exclude exactly the
  # alerts this exists for.
  defp event_ttl_for(%{metadata: %{} = m}) do
    with rule_str when is_binary(rule_str) <- Map.get(m, "rule_module"),
         {:ok, mod} <- existing_module(rule_str),
         true <- function_exported?(mod, :event_ttl_ms, 0),
         ttl when is_integer(ttl) and ttl > 0 <- mod.event_ttl_ms() do
      {:ok, ttl}
    else
      _ -> :error
    end
  end

  defp event_ttl_for(_), do: :error

  defp existing_module(str) do
    {:ok, String.to_existing_atom(str)}
  rescue
    ArgumentError -> :error
  end

  @doc """
  Resolve an active alert by its alert_type. Used by out-of-band detectors
  (e.g. `ReconcilerWatchdog`) that manage their own lifecycle independently
  of the `MonitoringTick` full dispatch cycle.
  """
  @spec resolve_alert_type(atom()) :: :ok
  def resolve_alert_type(alert_type) when is_atom(alert_type) do
    active = safe_active_alerts()

    case Enum.find(active, &(&1.alert_type == alert_type)) do
      nil ->
        :ok

      alert ->
        resolve(alert)
    end
  end

  @doc """
  Returns `true` if there is an active alert of the given `alert_type`.

  Used by out-of-band detectors (e.g. `DispatchWatchdog`) to key their
  submit/resolve decisions on the *persisted* alert rather than node-local
  state — so a freshly-promoted leader resolves an alert a previous leader
  raised (B-491).
  """
  @spec alert_active?(atom()) :: boolean()
  def alert_active?(alert_type) when is_atom(alert_type) do
    Enum.any?(safe_active_alerts(), &(&1.alert_type == alert_type))
  end

  @doc """
  Resolve active alerts of `rule_module`'s type whose scope is in
  `scope_keys`. For out-of-band scope-keyed detectors (e.g.
  `ReconcilerDivergenceDetector`) that own their own lifecycle and must
  clear specific scoped alerts when their condition clears, without
  touching unrelated alerts of the same type.

  Resolution is keyed on `(alert_type, service_name)` — the same identity
  `upsert_finding/2` writes — so a divergence alert for one
  `{project, server}` pair is resolved independently of the others.
  Idempotent: a scope with no active alert is a no-op. Does NOT gate on
  `monitoring_managed?/1` (these rules are intentionally absent from the
  Registry, so that check is always false for them); the caller is the
  explicit owner of these alerts.
  """
  @spec resolve_scoped(module(), [term()]) :: :ok
  def resolve_scoped(_rule_module, []), do: :ok

  def resolve_scoped(rule_module, scope_keys) do
    type = alert_type(rule_module)
    names = MapSet.new(scope_keys, &service_name(rule_module, &1))

    Enum.each(safe_active_alerts(), fn alert ->
      if alert.alert_type == type and MapSet.member?(names, alert.service_name) do
        resolve(alert)
      end
    end)

    :ok
  end

  @doc """
  Resolve every active alert of `rule_module`'s type EXCEPT those whose scope
  is in `keep_scope_keys` (B-84). For an out-of-band detector whose pass saw
  its whole domain: whatever it did not re-detect has cleared. The caller
  must only use this after a complete observation — an incomplete one must
  go through `resolve_scoped/2` with the scopes it actually covered.
  """
  @spec resolve_scoped_except(module(), [term()]) :: :ok
  def resolve_scoped_except(rule_module, keep_scope_keys) do
    type = alert_type(rule_module)
    keep = MapSet.new(keep_scope_keys, &service_name(rule_module, &1))

    Enum.each(safe_active_alerts(), fn alert ->
      if alert.alert_type == type and not MapSet.member?(keep, alert.service_name) do
        resolve(alert)
      end
    end)

    :ok
  end

  @doc """
  Partial dispatch: upserts findings without resolving other active alerts.

  Used by out-of-band finders (e.g. `ReconcilerWatchdog`) that submit a
  single finding independently of the main `MonitoringTick`. Calling
  `dispatch/1` with a partial list would incorrectly resolve alerts the
  caller never evaluated.
  """
  @spec dispatch_findings([Finding.t()]) :: :ok
  def dispatch_findings(findings) do
    active = safe_active_alerts()
    active_by_key = Map.new(active, fn a -> {{a.service_name, a.alert_type}, a} end)
    attribution = attribution_context(findings, active)

    Enum.each(findings, fn f ->
      if not suppressed?(f) do
        upsert_finding(f, Map.get(active_by_key, finding_key(f)), attribution)
      end
    end)

    :ok
  end

  # Loaded once per dispatch, and only when there is something to attribute:
  # the project/database/host lookup tables, plus the affected-project links the
  # open alerts already have (so an unchanged set costs no writes).
  defp attribution_context([], _active), do: nil

  defp attribution_context(_findings, active) do
    %{ctx: Attribution.load_context(), links: load_affected_links(Enum.map(active, & &1.id))}
  end

  defp load_affected_links([]), do: %{}

  defp load_affected_links(alert_ids) do
    AlertAffectedProject
    |> Ash.Query.filter(alert_id in ^alert_ids)
    |> Ash.read!(authorize?: false)
    |> Enum.group_by(& &1.alert_id)
  rescue
    e ->
      Logger.warning("Monitoring: affected-project links load failed: #{Exception.message(e)}")
      %{}
  end

  defp finding_key(%Finding{rule_module: mod, scope_key: scope}), do: {service_name(mod, scope), alert_type(mod)}

  defp service_name(rule_module, nil), do: short_name(rule_module)
  defp service_name(_, scope) when is_binary(scope), do: scope
  defp service_name(_, scope), do: inspect(scope)

  defp alert_type(rule_module) do
    # to_existing_atom, not to_atom: every registered rule's underscored
    # short name already exists as an atom (the Alert.alert_type one_of is
    # derived from the same registry — alert_type_coverage_test enforces
    # it), so the safe variant is semantically identical here and the
    # atom table cannot be grown from outside input.
    rule_module
    |> short_name()
    |> String.to_existing_atom()
  end

  defp short_name(mod) do
    mod
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  defp suppressed?(finding) do
    suppression_active?(finding) or in_maintenance?(finding)
  end

  defp suppression_active?(finding) do
    rule_str = to_string(finding.rule_module)
    scope = finding.scope_key

    case AlertSuppression.active_for_rule(%{rule_module: rule_str, scope_key: scope},
           authorize?: false
         ) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  rescue
    e ->
      Logger.warning("Monitoring.suppression_active? failed: #{Exception.message(e)}")
      false
  end

  defp in_maintenance?(%Finding{scope_key: nil}), do: false

  defp in_maintenance?(%Finding{scope_key: scope_key}) do
    case MaintenanceWindow.active_for_scope(authorize?: false) do
      {:ok, windows} ->
        Enum.any?(windows, fn w ->
          servers = w.affected_servers || []
          scope_key in servers or scope_key == platform_scope?(w)
        end)

      _ ->
        false
    end
  rescue
    e ->
      Logger.warning("Monitoring.in_maintenance? failed: #{Exception.message(e)}")
      false
  end

  defp platform_scope?(%{affected_servers: servers}) when is_list(servers), do: "platform" in servers

  defp platform_scope?(_), do: false

  defp upsert_finding(%Finding{} = f, existing, attribution) do
    consecutive_failures =
      case existing do
        nil -> 1
        %{status: :resolved} -> 1
        %{consecutive_failures: n} -> n + 1
      end

    # B-3234: preserve the ORIGINAL start across resolve→re-fire cycles. A
    # re-open used to stamp `first_failed_at = now`, and a one-shot migration
    # on 2026-11-25 stamped every long-open alert with `updated_at` — the
    # surviving `consecutive_failures` (~5226) proved it was the migration and
    # not a re-open. From here on the age lives in `original_first_failed_at`
    # and is written on every upsert, so no future writer can reset it.
    prior_start =
      case existing do
        %{original_first_failed_at: %DateTime{} = ts} ->
          ts

        %{first_failed_at: %DateTime{} = ts} ->
          ts

        _ ->
          # A resolved alert is outside `safe_active_alerts/0`, so the re-fire
          # path arrives with `existing == nil`. Recover the original from the
          # parked row using the same identity the upsert uses, otherwise a
          # resolve→re-fire would still start a fresh (and wrong) age.
          key_service = service_name(f.rule_module, f.scope_key)
          key_type = alert_type(f.rule_module)

          case Alert
               |> Ash.Query.filter(service_name == ^key_service and alert_type == ^key_type)
               |> Ash.read_one(authorize?: false) do
            {:ok, %{original_first_failed_at: %DateTime{} = ts}} -> ts
            {:ok, %{first_failed_at: %DateTime{} = ts}} -> ts
            _ -> nil
          end
      end

    {first_failed_at, original_first_failed_at} =
      case prior_start do
        nil ->
          now = DateTime.utc_now()
          {now, now}

        ts ->
          {ts, ts}
      end

    # B-1067: `notified_at` SURVIVES a resolve→re-fire, so the cooldown governs a
    # flapping alert instead of being reset by it.
    #
    # It used to be nil-ed on re-open, which made the 30-minute cooldown apply only
    # to an alert that stayed continuously open — exactly the case that is rare.
    # A condition that crosses its threshold, clears, and crosses again notified on
    # EVERY crossing, and sent a recovery message on every clear. Measured over the
    # 7 days to 2026-08-11: 627 of 1,590 consecutive re-fires landed inside the
    # cooldown window (39%), and `meilisearch_memory_high` on a compute host alone sent 381
    # Discord messages from ONE alert row, one roughly every 20 minutes for five days.
    #
    # Keeping the timestamp means a re-fire is judged against when we last SPOKE,
    # not against whether the row happened to be resolved in between — which is what
    # M11's "renotification more often than the cooldown means we tuned the wrong
    # threshold" was always asking for. Nothing is lost: once the cooldown expires the
    # re-fire notifies normally, and a genuinely new problem (no prior notification)
    # still notifies immediately.
    notified_at =
      case existing do
        nil -> nil
        %{notified_at: ts} -> ts
      end

    shadow = in_shadow?(f.rule_module)
    service_name = service_name(f.rule_module, f.scope_key)
    attributed = attribute(f, service_name, existing, attribution)
    rule_tier = rule_tier(f.rule_module, shadow)
    # B-64: a test environment's alert pages only for a total outage (EnvironmentPolicy).
    project_env = project_environment(attributed.project_id, attribution)
    tier = EnvironmentPolicy.cap_route(rule_tier, project_env, alert_type(f.rule_module))
    severity = severity_for_tier(tier, f.severity)

    metadata =
      (f.metadata || %{})
      |> Map.merge(%{
        "rule_module" => to_string(f.rule_module),
        "runbook_path" => safe_runbook_path(f.rule_module),
        "shadow" => shadow,
        "tier" => to_string(tier),
        "slo_id" => safe_slo_id(f.rule_module),
        # B-3219: a rule may narrow the hint per finding (restart-only vs
        # reboot-owed) so the hint and metadata.remediation never contradict
        # each other in the same payload.
        "remediation_hint" => (f.metadata || %{})["remediation_hint"] || safe_remediation_hint(f.rule_module),
        # B-1610: who remediates it — read by the agent over active_alerts.
        # B-1816: a finding may name a narrower remediation than its rule's
        # default (a restart-only host is not a reboot).
        # B-3222: a rule may narrow ownership for a specific finding (an
        # ESM-only CVE is a human decision, not the agent's apt upgrade).
        "remediation" => OpsCenter.Monitoring.Rule.remediation_metadata_for(f.rule_module, f)
      })
      |> Map.merge(context_metadata(f))
      |> Map.merge(capped_metadata(rule_tier, tier, project_env))
      |> enrich_with_recent_decisions(f.scope_key)
      |> enrich_with_budget(f)

    status = next_status(existing)
    alert_type = alert_type(f.rule_module)

    params = %{
      service_name: service_name,
      alert_type: alert_type,
      category: Category.for_rule(f.rule_module, alert_type),
      project_id: attributed.project_id,
      severity: severity,
      status: status,
      message: f.message,
      consecutive_failures: consecutive_failures,
      first_failed_at: first_failed_at,
      original_first_failed_at: original_first_failed_at,
      notified_at: notified_at,
      # `upsert_finding/2` only ever runs for a FIRING finding (a cleared one goes
      # through `Alert.resolve/1`), so nothing reaching here is resolved.
      # `resolved_at` used to be left at whatever the last resolution wrote, which
      # is why the board carried rows whose `resolved_at` PRECEDED their own
      # `first_failed_at`.
      resolved_at: nil,
      metadata: metadata
    }

    case Alert.upsert_for_service(params, authorize?: false) do
      {:ok, alert} ->
        sync_affected_projects(alert, attributed, attribution)
        broadcast_alert_update(alert)
        maybe_notify(alert, shadow, tier, f.rule_module)
        emit_fired_signal(alert, existing, attributed)

      {:error, reason} ->
        Logger.warning("Monitoring.dispatch upsert failed: #{inspect(reason)}")
    end
  end

  # B-2479: a signal per EPISODE, not per tick. A still-firing alert is
  # re-upserted every minute; only the open (first firing, or re-firing after a
  # resolve) is a new observation.
  defp emit_fired_signal(alert, existing, attributed) do
    if is_nil(existing) or existing.status == :resolved do
      ids = [attributed.project_id | Map.keys(attributed.affected || %{})]
      Signals.emit(Signals.alert_fired(alert, Signals.project_slugs(ids)))
    end

    :ok
  end

  # Attribution that could not be computed (lookup tables failed to load) must
  # not ERASE what an earlier tick already knew: `project_id` is an upsert
  # field, so writing nil would strip the owner off a live alert.
  defp attribute(f, service_name, _existing, %{ctx: %{loaded: true} = ctx}) do
    Attribution.resolve(f, service_name, ctx)
  end

  defp attribute(_f, _service_name, existing, _unavailable) do
    %{project_id: existing && existing.project_id, affected: nil, host: nil}
  end

  # Make the alert's affected-project rows match `attributed.affected`. Diffed
  # against the links loaded at the top of the dispatch, so a steady alert
  # writes nothing. Best-effort: a failure here leaves the old audience, it
  # never blocks the alert itself.
  defp sync_affected_projects(_alert, %{affected: nil}, _attribution), do: :ok

  defp sync_affected_projects(alert, %{affected: desired}, %{links: links}) do
    current = links |> Map.get(alert.id, []) |> Map.new(&{&1.project_id, &1})

    Enum.each(desired, fn {project_id, via} ->
      case Map.get(current, project_id) do
        nil ->
          # Upsert, not create: the diff is against links loaded at the top of
          # this dispatch, and a concurrent writer (the peer replica's tick, a
          # re-detected alert landing mid-window) may have created the same
          # link meanwhile — the unique identity would reject the blind
          # create, the rescue would swallow the whole sync, and the log line
          # would carry an empty Ash message. A conflict refreshes `via`.
          Ash.create!(
            AlertAffectedProject,
            %{alert_id: alert.id, project_id: project_id, via: via},
            authorize?: false,
            upsert?: true,
            upsert_identity: :unique_alert_project,
            upsert_fields: [:via]
          )

        %{via: ^via} ->
          :ok

        link ->
          Ash.update!(link, %{via: via}, action: :set_via, authorize?: false)
      end
    end)

    current
    |> Map.drop(Map.keys(desired))
    |> Enum.each(fn {_project_id, link} -> Ash.destroy!(link, authorize?: false) end)
  rescue
    e ->
      # `Exception.message/1` of an Ash error renders empty for some classes
      # (seen 2026-11-16: "affected-project sync failed for <id>: " with the
      # actual "alert_id has already been taken" body invisible) — inspect it.
      Logger.warning("Monitoring: affected-project sync failed for #{alert.id}: #{inspect(e, limit: 12)}")
  end

  defp sync_affected_projects(_alert, _attributed, _attribution), do: :ok

  # B-64: from the dispatch's attribution tables when loaded (one read per
  # dispatch), else one lookup.
  defp project_environment(nil, _attribution), do: nil

  defp project_environment(id, %{ctx: %{loaded: true, id_to_environment: envs}}), do: Map.get(envs, id)

  defp project_environment(id, _attribution), do: EnvironmentPolicy.environment_of_project_id(id)

  # B-64: say on the alert why it did not page. Nothing changes for an alert
  # whose route was not capped.
  defp capped_metadata(rule_tier, tier, env) when rule_tier != tier,
    do: %{"environment" => to_string(env), "tier_capped_from" => to_string(rule_tier)}

  defp capped_metadata(_rule_tier, _tier, _env), do: %{}

  defp severity_for_tier(:dashboard, _declared), do: :info

  # B-1432: `:notify` used to flatten EVERY finding to :warning, so a critical
  # advisory was indistinguishable from a trivial one on the board. That is how
  # the ash_authentication OAuth2/OIDC account-takeover sat among ~100 rows all
  # rendered `warning`, with its real rating buried in metadata.cvss_rating.
  #
  # Severity is display, ordering and the Discord colour. It does NOT decide
  # who gets woken — that is the rule's TIER, and this rule is still :notify,
  # so nothing pages. Letting the declared severity through therefore costs no
  # extra noise and makes a critical visible at a glance.
  defp severity_for_tier(:notify, declared), do: declared
  defp severity_for_tier(:page, declared), do: declared
  defp severity_for_tier(_, declared), do: declared

  defp context_metadata(%Finding{rule_module: mod, scope_key: scope} = f) do
    multiplier = defer_multiplier(mod, scope)

    if multiplier > 1.0 do
      Map.merge(f.metadata || %{}, %{
        "context_deflected" => true,
        "threshold_multiplier" => multiplier
      })
    else
      %{}
    end
  end

  defp enrich_with_recent_decisions(metadata, scope_key) do
    decisions = fetch_recent_decisions(scope_key)

    if decisions == [] do
      metadata
    else
      Map.put(metadata, "recent_decisions", format_decisions(decisions))
    end
  end

  defp fetch_recent_decisions(nil), do: []

  defp fetch_recent_decisions(scope_key) do
    with {:ok, projects} <-
           Ash.read(Project, action: :by_slug, arguments: %{slug: scope_key}, authorize?: false),
         [%{id: project_id}] <- projects do
      ReconcilerDecision
      |> Ash.Query.filter(project_id == ^project_id)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(3)
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, rows} -> rows
        _ -> []
      end
    else
      _ -> []
    end
  rescue
    e ->
      Logger.warning("Monitoring.fetch_recent_decisions failed: #{Exception.message(e)}")
      []
  end

  defp format_decisions(decisions) do
    Enum.map(decisions, fn d ->
      %{
        decision: d.decision,
        project_id: d.project_id,
        server_id: d.server_id,
        inserted_at: d.inserted_at
      }
    end)
  end

  defp resolve(alert, opts \\ []) do
    # B-1062: an age-out closes the alert without a recovery message.
    # B-1067: and a recovery is only sent for a firing we actually ANNOUNCED.
    was_notified = announced_this_episode?(alert) and Keyword.get(opts, :notify?, true)

    duration_seconds =
      if alert.first_failed_at do
        DateTime.diff(DateTime.utc_now(), alert.first_failed_at, :second)
      end

    case Alert.resolve(alert, authorize?: false) do
      {:ok, resolved} ->
        broadcast_alert_update(resolved)

        if was_notified and not false_positive?(duration_seconds) do
          DiscordNotifier.notify_recovery(resolved)
          # B-160: push rides the identical gate — the <60s flap suppression
          # and the "did we announce this firing" check live right here, and
          # the dispatcher is best-effort (never raises).
          MobilePush.notify_recovery(resolved)

          record_notification(resolved, :alert_resolved)
        end

        enqueue_incident_draft(resolved)

        Signals.emit(Signals.alert_resolved(resolved, Signals.project_slugs([resolved.project_id])))

      {:error, reason} ->
        Logger.warning("Monitoring.dispatch resolve failed: #{inspect(reason)}")
    end
  end

  defp false_positive?(seconds) when is_integer(seconds) and seconds < 60, do: true
  defp false_positive?(_), do: false

  @doc """
  B-1067: did we announce THIS firing, as opposed to some earlier one?

  Now that `notified_at` survives a re-open, its mere presence no longer means
  "the operator was told about the problem that is now resolving" — it may be
  left over from a firing hours ago whose repeat the cooldown suppressed. Sending
  a recovery for a firing nobody heard about is M11's "recovery messages louder
  than the original" in its purest form: the only message about an incident would
  be the one saying it is over.

  `notified_at >= first_failed_at` answers it with no extra state, because
  `first_failed_at` is reset to now on every re-open. Notified at or after this
  episode began: we spoke, so a recovery is a genuine pairing. Notified before:
  the announcement belonged to a previous episode, so this one closes silently.
  """
  @spec announced_this_episode?(map()) :: boolean()
  def announced_this_episode?(%{notified_at: %DateTime{} = notified, first_failed_at: %DateTime{} = started}),
    do: DateTime.compare(notified, started) != :lt

  def announced_this_episode?(_), do: false

  defp enqueue_incident_draft(alert) do
    %{alert_id: alert.id}
    |> OpsCenter.Jobs.IncidentDraftWorker.new()
    |> Oban.insert()
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Monitoring: failed to enqueue incident draft: #{inspect(reason)}")
    end
  rescue
    e -> Logger.warning("Monitoring: failed to enqueue incident draft: #{inspect(e)}")
  end

  defp maybe_notify(_alert, true, _tier, _rule_module), do: :ok
  defp maybe_notify(_alert, false, :dashboard, _rule_module), do: :ok

  # B-1538: the ack check is the FIRST thing asked, not a condition tucked inside
  # the already-notified branch. It used to sit only there, so an alert
  # acknowledged before its first notification announced itself anyway — the one
  # case where the mute was applied early enough to save the interruption entirely.
  defp maybe_notify(alert, false, _tier, rule_module) do
    cond do
      # B-2621 switch: when situation notifications are authoritative, the
      # per-alert announce stands down — the situation queue ranks, owns and
      # notifies (P1 page / P2 once / P3+P4 digest). Recoveries stay quiet
      # automatically: they only fire for firings this path announced.
      SituationNotifier.authoritative?() -> :ok
      acked?(alert) -> :ok
      # B-2318: someone has claimed this {project, category} batch and is
      # working it — the alert stays on the board but does not interrupt.
      batch_claimed?(alert) -> :ok
      in_notify_grace?(alert, notify_grace_seconds(rule_module, alert), DateTime.utc_now()) -> :ok
      maintenance_grace?(alert, DateTime.utc_now()) -> :ok
      is_nil(alert.notified_at) -> do_notify(alert)
      cooldown_expired?(alert, alert.notified_at) -> do_notify(alert)
      true -> :ok
    end
  end

  # (catch-all removed: the first clause above matches every notify? value the
  # callers can pass — Elixir 1.20's type system flags the fallthrough as dead)

  @doc """
  How long this firing stays quiet before it may notify, in seconds.

  A rule whose remediation owner is `:converger` (see `t:OpsCenter.Monitoring.Rule.remediation/0`)
  is fixed by a deterministic mechanism — the reconciler, a Converger, a job. Of
  the 175 alerts raised 2026-10-07..21, 69 were converger-owned and resolved on
  their own, most within one or two ticks, and every one of them still sent a
  Discord message. That is the noise that teaches the operator to stop reading.

  So a converger-owned firing stays on the board but does not notify until it has
  outlived the self-heal grace (5 min by default). If the mechanism fixes it
  first, the firing was never announced, and `announced_this_episode?/1` keeps
  the recovery quiet too. If it does not, the alert is the self-heal failing, and
  it notifies as before. A rule may declare its own grace with
  `c:OpsCenter.Monitoring.Rule.notify_grace_seconds/0`.

  `:critical` findings get no grace: a total outage (`all_replicas_down`) pages
  at once even when a converger is already on it.
  """
  @spec notify_grace_seconds(module(), map()) :: non_neg_integer()
  def notify_grace_seconds(_rule_module, %{severity: :critical}), do: 0

  def notify_grace_seconds(rule_module, alert) do
    case rule_grace(rule_module) do
      s when is_integer(s) and s >= 0 -> s
      _ -> if converger_owned?(alert), do: self_heal_grace_minutes() * 60, else: 0
    end
  end

  @doc "Is the firing younger than `grace_seconds`? (pure)"
  @spec in_notify_grace?(map(), non_neg_integer(), DateTime.t()) :: boolean()
  def in_notify_grace?(%{first_failed_at: %DateTime{} = started}, grace_seconds, now) when grace_seconds > 0,
    do: DateTime.diff(now, started, :second) < grace_seconds

  def in_notify_grace?(_alert, _grace_seconds, _now), do: false

  @maintenance_tools ["apply_host_updates", "restart_host_unit", "reboot_host"]
  @maintenance_lookback_s 600

  # A host the maintenance dispatcher just worked on gets the self-heal grace on
  # its own alerts, critical included. The fleet lease is released as soon as
  # apt returns, but a needrestart-driven HAProxy restart is still `activating`
  # on the next tick: 2026-10-20/21 raised five critical "CONTROL-PLANE HAIRPIN
  # DOWN" / `managed_service_down` alerts on a compute host-7, each one minute after an
  # executed apply_host_updates and each clear a minute later. If the host is
  # still down when the grace runs out, the alert notifies as before.
  defp maintenance_grace?(alert, now) do
    with host when is_binary(host) <- alert_host(alert),
         true <- in_notify_grace?(alert, self_heal_grace_minutes() * 60, now) do
      host in recently_maintained_hosts(recent_maintenance_proposals(now), now)
    else
      _ -> false
    end
  end

  @doc """
  The server an alert is about, when it is about one (pure): `metadata.server`
  / `metadata.server_name`, else a `serverN` scope (`a compute host`,
  `haproxy.service/a compute host`).
  """
  @spec alert_host(map()) :: String.t() | nil
  def alert_host(%{metadata: %{"server" => s}}) when is_binary(s), do: s
  def alert_host(%{metadata: %{"server_name" => s}}) when is_binary(s), do: s

  def alert_host(%{service_name: name}) when is_binary(name) do
    last = name |> String.split("/") |> List.last()
    if Regex.match?(~r/^server\d+$/, last), do: last
  end

  def alert_host(_), do: nil

  @doc """
  Servers a maintenance action ran on within the lookback (pure): executed
  ones by `executed_at` (10 min), still-executing ones approved within the hour.
  """
  @spec recently_maintained_hosts([map()], DateTime.t()) :: [String.t()]
  def recently_maintained_hosts(proposals, now) do
    cutoff = DateTime.shift(now, second: -@maintenance_lookback_s)

    for p <- proposals,
        to_string(p.tool_name) in @maintenance_tools,
        recent_maintenance?(p, cutoff),
        server = (p.tool_args || %{})["server"],
        is_binary(server),
        uniq: true,
        do: server
  end

  # Bounded by the longest fleet lease (a reboot, 60 min), so a row left in
  # `:executing` cannot delay a host's alerts forever.
  defp recent_maintenance?(%{status: :executing, approved_at: %DateTime{} = at}, cutoff),
    do: DateTime.after?(at, DateTime.shift(cutoff, second: @maintenance_lookback_s - 3600))

  defp recent_maintenance?(%{status: :executed, executed_at: %DateTime{} = at}, cutoff), do: DateTime.after?(at, cutoff)

  defp recent_maintenance?(_, _), do: false

  defp recent_maintenance_proposals(now) do
    cutoff = DateTime.shift(now, second: -@maintenance_lookback_s)

    AgentActionProposal
    |> Ash.Query.filter(
      tool_name in ^@maintenance_tools and
        (status == :executing or (status == :executed and executed_at > ^cutoff))
    )
    |> Ash.Query.limit(50)
    |> Ash.read!(authorize?: false)
  rescue
    e ->
      Logger.warning("Monitoring.recent_maintenance_proposals failed: #{Exception.message(e)}")
      []
  end

  defp converger_owned?(%{metadata: %{"remediation" => %{"owner" => "converger"}}}), do: true
  defp converger_owned?(_), do: false

  defp rule_grace(rule_module) do
    if function_exported?(rule_module, :notify_grace_seconds, 0),
      do: rule_module.notify_grace_seconds()
  rescue
    _ -> nil
  end

  defp self_heal_grace_minutes do
    :ops_center
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:self_heal_grace_minutes, @default_self_heal_grace_minutes)
  end

  defp batch_claimed?(alert) do
    OpsCenter.Domain.AlertClaim.claimed?(alert.project_id, Map.get(alert, :category))
  end

  defp acked?(%{acknowledged_until: %DateTime{} = until}) do
    DateTime.before?(DateTime.utc_now(), until)
  end

  defp acked?(_), do: false

  @doc """
  B-1538: the status a re-observed finding should carry, computed from the row
  that is already there.

  `:status` has to stay in `Alert`'s `upsert_fields` — an alert that resolved and
  re-fired must come back to `:active`, and that transition happens through this
  upsert. But the previous code reached that correct outcome by passing a
  hardcoded `status: :active` on EVERY evaluation, which also silently reverted
  every acknowledgement an operator had made, usually within a minute. The board
  therefore could not tell a finding that had been triaged four times from one
  nobody had ever opened.

  So the transition is computed rather than asserted:

  * no existing row, or `:active` / `:resolved` → `:active`. A still-failing
    condition is on the board.
  * `:acknowledged` with a LIVE `acknowledged_until` → stays `:acknowledged`.
    The operator's verdict outranks the reporter, exactly as `Server.status`
    outranks its own heartbeat reporter.
  * `:acknowledged` with an EXPIRED (or missing) deadline → `:active`. A mute
    lapses on its own; nothing has to remember to un-mute it, and a condition
    that is still true comes back by itself.
  """
  def next_status(nil), do: :active

  def next_status(%{status: :acknowledged} = alert) do
    if acked?(alert), do: :acknowledged, else: :active
  end

  def next_status(_existing), do: :active

  defp do_notify(alert) do
    DiscordNotifier.notify_alert(alert)
    # B-160: parallel push dispatcher beside Discord — additive, best-effort;
    # a push failure must never break this path.
    MobilePush.notify_alert(alert)

    record_notification(alert, :alert_fired)

    Ash.update!(alert, %{notified_at: DateTime.utc_now()}, action: :update, authorize?: false)
  rescue
    e -> Logger.warning("Monitoring.dispatch notify update failed: #{inspect(e)}")
  end

  defp cooldown_expired?(alert, notified_at) do
    DateTime.diff(DateTime.utc_now(), notified_at, :minute) >= backoff_minutes(alert)
  end

  @doc """
  B-1067: how long to stay quiet about an alert we have already announced, based
  on how much we have already said about it in the last 24 h.

  A flat cooldown answers "how often may I repeat myself" with one number, and
  that number cannot be right for both a problem discovered five minutes ago and
  one that has been true for five days. The second is where the noise lives: over
  the 7 days to 2026-08-11, eight alert scopes produced 1,450 of 2,362 Discord
  messages, all of them repeats about conditions the operator already knew about.

  So the interval widens with the number of times we have already fired about
  this exact alert in the last 24 h:

      < 2 prior   →  30 min   (the old flat cooldown — unchanged for new problems)
      < 5         →   2 h
      < 10        →   6 h
      otherwise   →  12 h

  Keyed on notifications actually SENT rather than on the alert's age, for two
  reasons. Age resets on every re-open, so a flapping alert would look
  permanently new and never back off — the exact case this exists for. And a row
  that fired months ago, resolved, and fires again today is a NEW incident that
  deserves a prompt message, which an age-based rule keyed on `inserted_at` would
  wrongly suppress.

  The window is self-clearing: stop the problem and the count drains, so the next
  occurrence is announced promptly again. Nothing is ever silenced permanently —
  an unresolved alert still speaks twice a day, and it stays on `/drift` and in
  `active_alerts` continuously, which is where a standing condition belongs (M1:
  "the dashboard is rich; the phone is silent").
  """
  @spec backoff_minutes(map()) :: pos_integer()
  def backoff_minutes(alert), do: backoff_for_count(recent_fire_count(alert), cooldown_minutes())

  @doc """
  Pure tier table for `backoff_minutes/1` (public for testing): prior fires in
  the last 24 h → minutes of quiet. `base` is the configured flat cooldown, so
  the first tier stays whatever it was.
  """
  @spec backoff_for_count(non_neg_integer(), pos_integer()) :: pos_integer()
  def backoff_for_count(n, base) when n < 2, do: base
  def backoff_for_count(n, _base) when n < 5, do: 120
  def backoff_for_count(n, _base) when n < 10, do: 360
  def backoff_for_count(_n, _base), do: 720

  # Counts only `:alert_fired` — a recovery message is paired with a fire we
  # already counted, so counting both would double the apparent noise and back
  # off twice as fast as the operator actually experienced it.
  defp recent_fire_count(%{id: id}) when not is_nil(id) do
    since = DateTime.shift(DateTime.utc_now(), day: -1)

    AlertNotification
    |> Ash.Query.filter(alert_id == ^id and notification_type == :alert_fired and sent_at > ^since)
    |> Ash.count(authorize?: false)
    |> case do
      {:ok, n} when is_integer(n) -> n
      _ -> 0
    end
  rescue
    # Never let the noise-damping query stop an alert being delivered: an
    # unreadable count falls back to the flat cooldown, which is the old
    # behaviour, not to silence.
    _ -> 0
  end

  defp recent_fire_count(_), do: 0

  defp cooldown_minutes do
    :ops_center
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:cooldown_minutes, @default_cooldown_minutes)
  end

  defp record_notification(alert, type) do
    AlertNotification.create!(
      %{
        alert_id: alert.id,
        channel: :discord,
        recipient: "discord_webhook",
        sent_at: DateTime.utc_now(),
        notification_type: type
      },
      authorize?: false
    )
  rescue
    e -> Logger.warning("Monitoring.dispatch record notification failed: #{inspect(e)}")
  end

  # B-1538: `:open`, not `:active` — an acknowledged alert is still the monitoring
  # loop's to manage. Reading only `:active` meant `dispatch/1` could not see a
  # muted row at all: `upsert_finding/2` got `existing == nil` and re-opened it as
  # `:active` on the very next tick (the bug), and the resolution sweep could
  # never resolve it once the condition cleared (the leak the bug was hiding).
  defp safe_active_alerts do
    case Ash.read(Alert, action: :open, authorize?: false) do
      {:ok, alerts} -> alerts
      _ -> []
    end
  rescue
    e ->
      Logger.warning("Monitoring.safe_active_alerts failed: #{Exception.message(e)}")
      []
  end

  defp in_shadow?(rule_module) do
    if function_exported?(rule_module, :shadow_until, 0) do
      case rule_module.shadow_until() do
        %DateTime{} = until ->
          DateTime.before?(DateTime.utc_now(), until)

        _ ->
          false
      end
    else
      false
    end
  rescue
    e ->
      Logger.warning("Monitoring.in_shadow? failed for #{inspect(rule_module)}: #{Exception.message(e)}")

      false
  end

  defp monitoring_managed?(%{metadata: %{} = m}) when map_size(m) > 0 do
    case Map.get(m, "rule_module") do
      nil ->
        false

      rule_module_str ->
        try do
          mod = String.to_existing_atom(rule_module_str)
          mod in Registry.rules()
        rescue
          ArgumentError -> false
        end
    end
  end

  defp monitoring_managed?(_), do: false

  defp safe_runbook_path(rule_module) do
    rule_module.runbook_path()
  rescue
    _ -> nil
  end

  defp safe_slo_id(rule_module) do
    rule_module.slo_id()
  rescue
    _ -> nil
  end

  defp safe_remediation_hint(rule_module) do
    rule_module.remediation_hint()
  rescue
    _ -> nil
  end

  defp rule_tier(rule_module, shadow) do
    if shadow do
      :dashboard
    else
      rule_module.route()
    end
  rescue
    _ -> :dashboard
  end

  defp enrich_with_budget(metadata, %Finding{} = f) do
    slo = safe_slo_id(f.rule_module)

    if is_nil(slo) or is_nil(f.scope_key) do
      metadata
    else
      sli = slo_to_sli(slo)

      if sli do
        case SliWindow.burn_rate(sli, f.scope_key, 60) do
          {:ok, rate} ->
            budget = compute_budget_remaining(rate)
            Map.put(metadata, "budget_remaining_minutes", budget)

          _ ->
            metadata
        end
      else
        metadata
      end
    end
  end

  defp slo_to_sli("A"), do: :public_availability
  defp slo_to_sli("B"), do: :health_check
  defp slo_to_sli("C"), do: :reconciler
  defp slo_to_sli("D"), do: :reconciler
  defp slo_to_sli("E"), do: :database_replication
  defp slo_to_sli("F"), do: :resource_metrics
  defp slo_to_sli(_), do: nil

  defp compute_budget_remaining(burn_rate) when burn_rate > 0 do
    thirty_days_minutes = 30 * 24 * 60
    trunc(thirty_days_minutes / burn_rate)
  end

  defp compute_budget_remaining(_), do: nil

  defp broadcast_alert_update(alert) do
    Broadcaster.broadcast(:alerts, %{
      event: :alert_updated,
      alert_id: alert.id,
      service_name: alert.service_name,
      status: alert.status
    })
  end

  @doc """
  Computes the context-deflection multiplier for a rule/scope pair.

  Per proposal §9.5: deflection only *widens* windows; it never silences
  entirely. Returns 1.0 (no deflection) or the rule's declared multiplier
  if the context is active. Rules read this multiplier and adjust their
  thresholds accordingly.
  """
  @spec defer_multiplier(module(), String.t() | nil) :: float()
  def defer_multiplier(rule_module, scope_key) do
    contexts = safe_defer_when(rule_module)

    Enum.reduce(contexts, 1.0, fn {ctx_type, opts}, acc ->
      case ctx_type do
        :project_deploy ->
          if scope_key != nil and deploy_in_flight?(scope_key) do
            max(acc, Keyword.get(opts, :threshold_multiplier, 1.0))
          else
            acc
          end

        :peer_recovery ->
          if peer_recovering?() do
            max(acc, Keyword.get(opts, :threshold_multiplier, 1.0))
          else
            acc
          end

        _ ->
          acc
      end
    end)
  end

  defp safe_defer_when(rule_module) do
    rule_module.defer_when()
  rescue
    e ->
      Logger.warning("Monitoring.safe_defer_when failed for #{inspect(rule_module)}: #{Exception.message(e)}")

      []
  end

  @doc """
  Returns true if the project has any open SwapAttempt row (i.e. a
  swap is in flight on at least one replica). Used by Playbook §9.5
  alert deflection to widen rule windows during legitimate deploys.

  B-012: switched from `ReplicaState.swap_phase != :idle` to
  `SwapAttempt.ended_at IS NULL`. The two queries had the same
  semantics during the dual-write window; this commit makes the
  SwapAttempt path authoritative.
  """
  def deploy_in_flight?(project_slug) do
    with {:ok, projects} <-
           Ash.read(Project,
             action: :by_slug,
             arguments: %{slug: project_slug},
             authorize?: false
           ),
         [%{id: project_id}] <- projects do
      OpsCenter.Domain.SwapAttempt
      |> Ash.Query.filter(project_id == ^project_id and is_nil(ended_at))
      |> Ash.exists?(authorize?: false)
    else
      _ -> false
    end
  rescue
    e ->
      Logger.warning("Monitoring.deploy_in_flight? failed: #{Exception.message(e)}")
      false
  end

  @doc """
  Returns true if any Fusebox peer recently transitioned from
  `:unreachable` to `:reachable` (within 90 seconds).

  Uses `PeerHealth.snapshot()` and checks for peers that are currently
  reachable AND were checked very recently (the first check after a
  status flip updates `checked_at`). A peer that has been reachable
  for more than 90s is considered stable, not recovering.
  """
  def peer_recovering? do
    case safe_peer_health_snapshot() do
      [] ->
        false

      snapshots ->
        now = DateTime.utc_now()

        Enum.any?(snapshots, fn {_server, status} ->
          recently_recovered?(status, now)
        end)
    end
  rescue
    e ->
      Logger.warning("Monitoring.peer_recovering? failed: #{Exception.message(e)}")
      false
  end

  defp safe_peer_health_snapshot do
    OpsCenter.ControlPlane.PeerHealth.snapshot()
  rescue
    e ->
      Logger.warning("Monitoring.safe_peer_health_snapshot failed: #{Exception.message(e)}")
      []
  end

  defp recently_recovered?(%{status: :reachable, checked_at: %DateTime{} = checked_at}, now) do
    seconds_since_check = DateTime.diff(now, checked_at, :second)

    seconds_since_check > 0 and seconds_since_check < 90
  end

  defp recently_recovered?(_, _), do: false
end

defmodule OpsCenter.Monitoring.Rule do
  @moduledoc """
  Behaviour every alert rule implements.

  Three callbacks:

    * `evaluate/0` returns the list of findings that are *currently*
      true. An empty list is a positive assertion that nothing is
      wrong — `Monitoring.dispatch/1` will resolve any active alert
      with this rule's key.
    * `runbook_path/0` returns a path under
      `infrastructure/runbooks/`. Enforced at boot — see
      `OpsCenter.Monitoring.Registry`. The proposal §6 anti-pattern
      is "alert without runbook"; this is the compile/boot-time
      check that prevents it.
    * `route/0` returns the notification tier for this rule
      (`:page`, `:notify`, or `:dashboard`). Default is `:page`.
      Used by the shadow-graduation mechanism (§5.6): a rule in
      shadow mode always routes to `:dashboard` regardless of its
      declared route.

  ## Shadow graduation

  Rules ship in shadow first (`route: :dashboard`) for one week to
  confirm zero false positives before they page. A rule opts into
  shadow mode by implementing `shadow_until/0` — returns a
  `DateTime.utc_now() + duration` on first deploy, then `nil` after
  the rule graduates.

  ## Why two callbacks instead of one Finding-with-runbook?

  The runbook attaches to the *rule*, not to each finding. A rule that
  fires for 50 projects in the same tick should point at one runbook,
  not 50 copies of the same path. Forces rule authors to think "one
  failure mode per module."
  """

  alias OpsCenter.Monitoring.Finding

  @callback evaluate() :: [Finding.t()]
  @callback runbook_path() :: String.t()
  @callback route() :: :page | :notify | :dashboard
  @callback shadow_until() :: DateTime.t() | nil

  @doc """
  Returns the SLI identifier this rule maps to (proposal §8).

  Used to enrich alert metadata with `slo_id` so the operator payload
  shows which SLO is burning.
  """
  @callback slo_id() :: String.t() | nil

  @doc """
  Returns a short remediation hint rendered in the alert payload
  (proposal §9.1).

  Example: "Check ReplicaState.swap_target_version vs intent.desired_version
  on /drift; clear the residual via the operator escape hatch if stuck."
  """
  @callback remediation_hint() :: String.t() | nil

  @doc """
  Context deflection: widens evaluation windows when the system is in
  a known transitional state (proposal §9.5).

  Returns a list of `{context_type, opts}` tuples. Supported contexts:

    * `{:project_deploy, threshold_multiplier: float}` — when any
      replica for the project has `swap_phase != :idle`, multiply the
      rule's threshold by the multiplier.
    * `{:peer_recovery, threshold_multiplier: float}` — when a Fusebox
      peer recently transitioned from `:unreachable` to `:reachable`,
      multiply the threshold by the multiplier.

  A rule that does not declare `defer_when/0` is evaluated with its
  normal windows regardless of context.
  """
  @callback defer_when() :: [{atom(), keyword()}]

  @doc """
  B-1062: how long an alert from this rule stays open after its last event, in
  ms — or `nil` (the default) for a rule that describes a STATE.

  Most rules describe a condition: `evaluate/0` keeps returning the finding
  while the condition holds, and `dispatch/1` resolves the alert the moment it
  stops. An event-sourced rule has no such condition. Its findings are submitted
  out-of-band when something HAPPENS, so it can only ever open an alert — there
  is nothing for a later tick to re-evaluate, and the row stays active forever.

  Four `host_security_warning` rows from one operator's fleet-wide `grep` of
  /etc/sudoers on 2026-08-10 were still active 23 h later, filling half the
  active-alert queue. The cost is not the rows, it is that an operator scanning
  the queue has to know from memory which half is a fossil.

  Declaring a TTL says "this alert describes an instant, and an instant goes
  stale". The alert is resolved once no further event has arrived for its scope
  within the window, quietly — an aged-out benign event must not announce its
  own recovery (M11). A recurrence re-opens it, so something genuinely repeating
  keeps its place in the queue.
  """
  @callback event_ttl_ms() :: pos_integer() | nil

  @doc """
  Whether this rule's findings are submitted by a JOB rather than produced by its
  own `evaluate/0`.

  A job-fired rule is a marker: `evaluate/0` returns `[]` on purpose, because the
  condition it describes changes on a build or a scan rather than on a monitoring
  tick. But `dispatch/1` resolves any active alert whose scope is absent from the
  finding set — so an honest `[]` reads as "everything recovered", and the loop
  quietly resolves alerts that a job had only just raised.

  Observed 2026-09-07: the first real OSV pass raised 64 `dep_vulnerable` alerts
  and the very next tick resolved 63 of them, one second later. The advisories
  were real and still applied; only the loop's inference was wrong.

  Declaring this keeps those alerts out of absence-based resolution, exactly as a
  rule that failed to evaluate is kept out. Their owner is the job.
  """
  @callback job_fired?() :: boolean()

  @doc """
  How long a firing stays on the board before it may notify, in seconds.

  `nil` (the default) means: the self-heal grace if the rule's owner is
  `:converger`, otherwise notify at once. A rule overrides it when one bad tick
  is not yet the problem it describes (`RuleEvaluateTimeout`: one killed tick is
  a minute of blindness; a rule that stays blind is the alert). `:critical`
  findings ignore it and notify at once.
  """
  @callback notify_grace_seconds() :: non_neg_integer() | nil

  @typedoc """
  B-1610: who remediates this rule's alerts.

    * `:converger` — a deterministic mechanism already self-heals it (the
      reconciler, a Converger, a Job); `note` names it. An alert that outlives
      the mechanism's grace is the self-heal failing, not a new owner.
    * `:agent` — the infrastructure agent may remediate it through `action`,
      an `OpsCenter.Agent.Policy.executable_tools/0` entry (or `:coder_handoff`,
      the coding-agent service's PR path), routed deterministically — not by model discretion.
    * `:human` — a human by POLICY: the security tier, majors, logins,
      capacity purchases, data-loss judgement. The agent reports, never fixes.
    * `:gap` — a human TODAY only because no fenced primitive exists yet;
      `note` names the missing piece. Shrinking this set is B-1608's goal.
    * `:none` — undeclared (the default). The coverage test rejects it.
  """
  @type remediation :: %{
          owner: :converger | :agent | :human | :gap | :none,
          action: atom() | nil,
          note: String.t() | nil
        }

  @doc """
  The rule's category — what kind of work fixes its alerts (see
  `OpsCenter.Monitoring.Category`). Optional: by default the central
  `alert_type => category` table decides, so implement this only when a rule
  genuinely belongs somewhere other than its alert type's default.
  """
  @callback category() :: atom()

  @optional_callbacks category: 0

  @doc "B-1610: the rule's declared remediation owner (see `t:remediation/0`)."
  @callback remediation() :: remediation()

  @doc """
  B-3222: a per-finding remediation override, or `nil` to keep the rule-level
  one. Use this when a rule has a documented exception — e.g. an ESM-only
  package advisory cannot be fixed by the agent's `apply_host_updates`.
  """
  @callback remediation_for(struct()) :: remediation() | nil

  @optional_callbacks remediation_for: 1

  @owners [:converger, :agent, :human, :gap, :none]

  @doc "The valid remediation owners."
  def owners, do: @owners

  @doc """
  Agent actions that are NOT ops_center executable tools: `:coder_handoff`
  (the coding-agent service opens a PR a human merges — dep advisories).
  """
  def harness_actions, do: [:coder_handoff]

  @doc "The alert-metadata shape of a remediation declaration (string keys, JSON-safe)."
  @spec remediation_metadata(module()) :: map()
  def remediation_metadata(rule_module) do
    r = rule_module.remediation()

    %{
      "owner" => to_string(Map.get(r, :owner, :none)),
      "action" => r |> Map.get(:action) |> then(&(&1 && to_string(&1))),
      "note" => Map.get(r, :note)
    }
  rescue
    _ -> %{"owner" => "none", "action" => nil, "note" => nil}
  end

  @doc """
  Resolve a finding's remediation metadata: an explicit override on the
  finding wins, then the rule's per-finding decision, then its rule-level
  declaration. Never leaves an alert with owner `"none"` when a rule knows
  better (B-3222/B-3223).
  """
  @spec remediation_metadata_for(struct(), struct() | map() | nil) :: map()
  def remediation_metadata_for(rule_module, finding) do
    case finding && Map.get(finding, :metadata) && Map.get(finding.metadata, "remediation") do
      override when is_map(override) ->
        override

      _ ->
        per_finding =
          if function_exported?(rule_module, :remediation_for, 1) do
            rule_module.remediation_for(finding)
          end

        case per_finding do
          nil -> remediation_metadata(rule_module)
          r -> normalise_remediation(r)
        end
    end
  rescue
    _ -> remediation_metadata(rule_module)
  end

  defp normalise_remediation(r) do
    %{
      "owner" => to_string(Map.get(r, :owner, :none)),
      "action" => r |> Map.get(:action) |> then(&(&1 && to_string(&1))),
      "note" => Map.get(r, :note)
    }
  end

  defmacro __using__(_opts) do
    quote do
      @behaviour OpsCenter.Monitoring.Rule

      @impl true
      def route, do: :page

      @impl true
      def shadow_until, do: nil

      @impl true
      def slo_id, do: nil

      @impl true
      def remediation_hint, do: nil

      @impl true
      def defer_when, do: []

      @impl true
      def event_ttl_ms, do: nil

      @impl true
      def job_fired?, do: false

      @impl true
      def remediation, do: %{owner: :none, action: nil, note: nil}

      @impl true
      def remediation_for(_finding), do: nil

      @impl true
      def notify_grace_seconds, do: nil

      defoverridable remediation: 0,
                     remediation_for: 1,
                     notify_grace_seconds: 0,
                     route: 0,
                     shadow_until: 0,
                     slo_id: 0,
                     remediation_hint: 0,
                     defer_when: 0,
                     event_ttl_ms: 0,
                     job_fired?: 0

      def safe_read(resource) do
        Ash.read(resource, authorize?: false)
      rescue
        e ->
          require Logger

          Logger.warning("#{__MODULE__}.safe_read #{inspect(resource)} failed: #{Exception.message(e)}")

          {:error, :read_failed}
      catch
        kind, reason ->
          require Logger

          Logger.warning("#{__MODULE__}.safe_read #{inspect(resource)} threw #{kind}: #{inspect(reason)}")

          {:error, :read_failed}
      end
    end
  end
end

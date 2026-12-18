defmodule OpsCenter.Domain.StepTiming do
  @moduledoc """
  B-2321: one append-only timing series for the steps of long fleet jobs:
  builds now, harness quality gates next (P2). It exists so their deadlines
  can come from measured history instead of hand-picked constants
  (`StaleBuildReaper`'s 90 min, coding_agent's `GateRunner` deadline).

  One row per (run, step). `step: "total"` is the whole run, so
  `sum(steps) ≈ total` checks the instrumentation: the gap is time no step
  names (queueing, artifact registration).

  Same shape rules as `OpsCenter.Domain.VmStartStep`:

    * **Names, not FKs.** `project_slug` is a string, so an unknown or renamed
      project never drops a row.
    * **Idempotent writes.** The identity on `(run_ref, step)` lets a writer
      re-send a run (the collector re-scans an overlap window; P2's gate
      poster retries) without double-counting.
    * **Bounded.** Pruned at 90 days by `OpsCenter.Jobs.PruneReconcilerDecisions`.
      Builds and gates are much rarer than VM starts, so percentiles need the
      longer window.

  Writers go through `OpsCenter.StepTimings`, the single write module.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @kinds [:build, :gate]
  @outcomes [:ok, :failed, :timeout, :skipped, :warning]

  @doc "The job kinds this series holds."
  def kinds, do: @kinds

  @doc "The outcomes a step can record."
  def outcomes, do: @outcomes

  postgres do
    table "step_timings"
    repo OpsCenter.Repo

    custom_indexes do
      # Retention prune.
      index [:occurred_at]
      # "p90 of other_app's gate dialyzer step this month": the query
      # this table exists to answer.
      index [:project_slug, :kind, :step, :occurred_at]
    end
  end

  code_interface do
    define :list, action: :read
  end

  actions do
    defaults [:read, :destroy]
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
    end

    policy action_type(:destroy) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :project_slug, :string do
      allow_nil? false
      public? true
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @kinds
    end

    attribute :step, :string do
      allow_nil? false
      public? true
      description ~s(The step name, e.g. "compile" or "dialyzer". "total" is the whole run.)
    end

    attribute :duration_ms, :integer do
      allow_nil? false
      public? true
      constraints min: 0
    end

    attribute :outcome, :atom do
      allow_nil? false
      default :ok
      public? true
      constraints one_of: @outcomes
    end

    attribute :cold, :boolean do
      allow_nil? false
      default false
      public? true

      description "The run had to build a cache (no _build, no dialyzer PLT). Kept out of warm stats."
    end

    attribute :source_ref, :string do
      public? true
      description "The commit the run was for."
    end

    attribute :run_ref, :string do
      allow_nil? false
      public? true
      description ~s(The run this row belongs to: "build_queue:<id>" or "gate:<id>".)
    end

    attribute :runner, :string do
      public? true
      description "The host, VM or worker node that ran it."
    end

    attribute :occurred_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When the step finished."
    end

    create_timestamp :inserted_at
  end

  identities do
    identity :run_step, [:run_ref, :step]
  end
end

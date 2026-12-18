defmodule OpsCenter.Domain.ManagedService do
  @moduledoc """
  Declarative registry for infrastructure that is NOT a `Project` (B-823).

  ## Why this exists

  OpsCenter models Projects extremely well — `ProjectIntent` declares, two
  heartbeats observe, the reconciler converges, ~57 rules watch. Anything that
  is not a Project gets none of that *by default*, and has historically been
  covered only after it broke, each time by a bespoke mechanism:

    * B-698 — a build host's haproxy sat `failed` for a week → a hardcoded watch-list
    * B-590 — "chat-vm was invisible to the whole control plane" → raw VM
      inventory, visible to a human who asks, but nothing that fires
    * B-726/B-818 — chat-vm destroyed, then down on both nodes for ~25h with
      every indicator green

  `ControlPlaneUnitFailed`'s own moduledoc states the diagnosis: *"ops_center
  models projects and replicas, never the host services that carry them."* That
  was written, a specific fix shipped, and the general problem stayed. This is
  the general fix: **one row per thing we run, so absence is detectable.**

  The registry is the declaration half of §1.1. Observation stays with whoever
  already sees the thing (`HostFact` for units, kernel truth for VMs) — this
  adds no new observation plumbing, it gives the existing plumbing something to
  be compared against.

  ## Liveness is declared, never inferred

  Every kind names what *proves* it alive, because three separate outages turned
  on getting this wrong:

    * systemd `active` lied — `RemainAfterExit=yes` reported `active` through the
      whole B-726 outage, for a VM that no longer existed;
    * kernel presence lied — the chat-vm VM ran for a day with no `beam` inside;
    * exit status lied — `db-backup` exited non-zero nightly for two weeks while
      its archive uploaded fine (B-821).

  So a `:timer` is judged on last-success age, never on exit state, and a
  `:pinned_vm` needs a service-level probe and not merely a process.

  ## Recovery is declared, not performed (decision D1)

  `recovery` names HOW to reconstitute the thing — a playbook path, a command —
  and nothing here executes it. That keeps Ansible the config engine and avoids
  a second config-management system, while making "how do I bring this back" a
  discoverable fact rather than tribal knowledge. B-818 is the worked example:
  restarting the chat-vm VM does *not* restore the service, because its config
  lives on the rootfs that was just recreated.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "managed_services"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :destroy
    define :upsert_by_name
    define :enabled, action: :enabled
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :name,
        :kind,
        :hosts,
        :liveness,
        :recovery,
        :criticality,
        :owner,
        :enabled,
        :converge
      ]
    end

    update :update do
      accept [
        :kind,
        :hosts,
        :liveness,
        :recovery,
        :criticality,
        :owner,
        :enabled,
        :converge
      ]
    end

    # Seeding (B-825) is declarative and re-runnable, so it upserts by name.
    create :upsert_by_name do
      accept [
        :name,
        :kind,
        :hosts,
        :liveness,
        :recovery,
        :criticality,
        :owner,
        :enabled,
        :converge,
        :agent_restartable,
        :restart_mode,
        :max_restarts_per_hour
      ]

      upsert? true
      upsert_identity :unique_name

      upsert_fields [
        :kind,
        :hosts,
        :liveness,
        :recovery,
        :criticality,
        :owner,
        :converge,
        :agent_restartable,
        :restart_mode,
        :max_restarts_per_hour
      ]
    end

    read :enabled do
      filter expr(enabled == true)
    end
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

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true

      description "Canonical name — a unit name (`meilisearch.service`), a pinned VM name (`chat-vm`), or a timer's job name (`db-backup`)."
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:pinned_vm, :host_unit, :timer, :data_service, :external, :ignored]

      description """
      What sort of thing this is, which determines how liveness is judged.
      `:host_unit` and `:pinned_vm` are evaluated today; `:timer`,
      `:data_service` and `:external` are declarable now and evaluated as their
      observation lands (B-828 and the Tier-2 work).

      `:ignored` (B-826) is the default-deny escape hatch: "we know this runs
      here, it is deliberately not managed, stop reporting it as undeclared". It
      is never judged for liveness — it exists so silencing a thing is a DECLARED
      FACT with an owner and a reason attached, rather than a name buried in a
      source-level exclusion list. That distinction is the whole of B-824.
      """
    end

    attribute :hosts, {:array, :string} do
      default []
      public? true

      description "Server names this must be running on. One finding per (service, host) so a two-node service reports each node separately."
    end

    attribute :liveness, :map do
      default %{}
      public? true

      description """
      Declared proof of life. Shape depends on `kind`; the map keeps room for the
      service-level probes the harder kinds need (`tcp` port, an endpoint path, a
      max last-success age) without a migration per probe type.
      """
    end

    attribute :recovery, :string do
      public? true

      description "How to reconstitute this — a playbook path or command. Declared only; nothing here runs it (decision D1)."
    end

    attribute :criticality, :atom do
      default :normal
      public? true
      constraints one_of: [:high, :normal, :low]

      description "Drives alert severity. `:high` is for things whose absence is an outage or a silent data risk."
    end

    attribute :owner, :string do
      public? true
      description "Who to route to. Free text for now."
    end

    attribute :enabled, :boolean do
      default true
      public? true

      description "Park a row without deleting it — deleting loses the recovery note and the fact that we ever knew about this."
    end

    attribute :converge, :map do
      default %{}
      public? true

      description "Tier-3 converger config (B-827): the primitive and its `:disabled | :shadow | :authoritative` mode. Inert until that ships."
    end

    # B-3220: an explicit OPT-IN for the agent's restart primitive. Absence of
    # a policy is a refusal, never permission to guess. Declared on the row so
    # changing an operator's mind is a data edit, not a code deploy.
    attribute :agent_restartable, :boolean do
      default false
      allow_nil? false
      public? true

      description "May the agent restart this running-but-wedged declared unit?"
    end

    attribute :restart_mode, :atom do
      default :restart
      allow_nil? false
      public? true
      constraints one_of: [:restart, :stop_start]

      description "`:stop_start` for units that need a full stop before a clean start (Meilisearch)."
    end

    attribute :max_restarts_per_hour, :integer do
      default 2
      allow_nil? false
      public? true

      description "Per-row ceiling on agent restarts, counted from executed proposals."
    end

    timestamps()
  end

  identities do
    identity :unique_name, [:name]
  end
end

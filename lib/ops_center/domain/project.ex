defmodule OpsCenter.Domain.Project do
  @moduledoc false

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Access.Checks.FleetOperator
  alias OpsCenter.ControlPlane.Changes.MaterializeCompositionAfterProject
  alias OpsCenter.ControlPlane.Changes.StampStackDefaults
  alias OpsCenter.ControlPlane.Changes.SyncIntentAfterProject
  alias OpsCenter.Domain.Project.Validations.DatabaseRequiredForStack
  alias OpsCenter.Domain.Project.Validations.EnvironmentLink
  alias OpsCenter.Domain.Project.Validations.FleetSeedDeclaration
  alias OpsCenter.Domain.Project.Validations.ProtectSystemProject
  alias OpsCenter.Monitoring.ProjectMonitor

  @doc """
  Bridge name to attach the cluster NIC to. Returns the override
  (`cluster_bridge_name`) when present, otherwise derives from the slug
  using the same convention Ansible's `cluster-networks.sh.j2` uses:
  `br-<slug-with-_-replaced-by->`. Returns `nil` when the project has
  no `network_id` (no cluster overlay configured).
  """
  @spec cluster_bridge(map()) :: String.t() | nil
  def cluster_bridge(%{network_id: nil}), do: nil

  def cluster_bridge(project) when is_map(project) do
    if cluster_overlay?(project), do: derive_cluster_bridge(project)
  end

  def cluster_bridge(_), do: nil

  defp derive_cluster_bridge(%{cluster_bridge_name: name}) when is_binary(name) and name != "", do: name

  defp derive_cluster_bridge(%{slug: slug}) when is_binary(slug), do: "br-" <> String.replace(slug, "_", "-")

  defp derive_cluster_bridge(_), do: nil

  # B-67: the longest display name (rename_project and the settings form).
  @name_max_length 100

  @doc "B-67: the longest allowed display name, in characters."
  @spec name_max_length() :: pos_integer()
  def name_max_length, do: @name_max_length

  @overlay_stacks [:phoenix, :otp]

  @doc """
  B-5167: does the project use its per-project VXLAN overlay? The overlay
  carries BEAM distribution (EnvBuilder builds cluster settings for
  `:phoenix` and `:otp` only) and, with `use_cluster_ip`, HAProxy's route to
  the overlay address. Any other stack gets nothing from it, so it gets no
  bridge and no network_id. A map without `:stack` keeps the old answer.
  """
  @spec cluster_overlay?(map()) :: boolean()
  def cluster_overlay?(%{use_cluster_ip: true}), do: true
  def cluster_overlay?(%{stack: stack}) when not is_nil(stack), do: stack in @overlay_stacks
  def cluster_overlay?(_), do: true

  postgres do
    table "projects"
    repo OpsCenter.Repo
  end

  @operator_only_fields ~w(slug database_name database_id target_servers artifact_source_slug
                           network_id release_cookie config composition mission_group
                           agent_query_enabled provisioned provisioned_at provisioning_error vm_ip release_module
                           release_name backend_release_name project_type port playbook stack
                           repo branch ticket_owner_id)a

  # B-4846: `sensitive?` only affects inspect; these hide the values from
  # non-admin readers (internal reads run with authorize?: false).
  field_policies do
    field_policy :release_cookie do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    field_policy :config do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if FleetOperator
      authorize_if expr(exists(memberships, user_id == ^actor(:id) and role in [:owner, :admin]))
    end

    field_policy :* do
      authorize_if always()
    end
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :by_slug, args: [:slug]
    define :by_status, args: [:status]
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :name,
        :slug,
        :repo,
        :branch,
        :domain,
        :domains,
        :database_name,
        :memory_mb,
        :disk_size_mb,
        :sidecar_path,
        :cpu_units,
        :health_path,
        :status,
        :config,
        :composition,
        :importance,
        :audience,
        :database_id,
        :target_servers,
        :playbook,
        :artifact_source_slug,
        :deploy_strategy,
        :health_check_strategy,
        :rollout_strategy,
        :port,
        :vm_ip,
        :release_module,
        :release_name,
        :network_id,
        :release_cookie,
        :project_type,
        :backend_release_name,
        :workspace_image_variant,
        :skip_env_regen,
        :discord_webhook_url,
        :mission_group,
        :environment,
        :environment_of,
        :app_environment_name,
        :agent_query_enabled,
        :stack
      ]

      validate DatabaseRequiredForStack
      # B-5260: test/live environment rules.
      validate EnvironmentLink
      # B-4852: slug / database_name reach shell scripts and SQL.
      validate match(:slug, ~r/\A[a-z][a-z0-9_-]{0,62}\z/),
        where: [changing(:slug)],
        message: "must be lowercase letters, digits, - or _ (max 63)"

      validate match(:database_name, ~r/\A[a-z_][a-z0-9_-]{0,62}\z/),
        where: [changing(:database_name)],
        message: "must be lowercase letters, digits, - or _ (max 63)"

      change StampStackDefaults

      # B-023: start a ProjectMonitor for the new project
      after_action(fn _changeset, project ->
        if project.id && project.slug do
          ProjectMonitor.start_child(project.id, project.slug)
        end

        {:ok, project}
      end)

      change MaterializeCompositionAfterProject

      # B-4852: slug / database_name reach shell scripts and SQL.
      validate match(:slug, ~r/\A[a-z][a-z0-9_-]{0,62}\z/),
        message: "must be lowercase letters, digits, - or _ (max 63)"

      validate match(:database_name, ~r/\A[a-z_][a-z0-9_-]{0,62}\z/),
        where: [present(:database_name)],
        message: "must be lowercase letters, digits, - or _ (max 63)"
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      validate ProtectSystemProject

      # B-023: stop the ProjectMonitor when the project is deleted
      after_action(fn _changeset, project ->
        if project.id do
          ProjectMonitor.stop(project.id)
        end

        {:ok, project}
      end)
    end

    update :update do
      require_atomic? false

      accept [
        :name,
        :slug,
        :repo,
        :branch,
        :domain,
        :domains,
        :database_name,
        :memory_mb,
        :disk_size_mb,
        :sidecar_path,
        :cpu_units,
        :health_path,
        :status,
        :config,
        :composition,
        :importance,
        :audience,
        :database_id,
        :target_servers,
        :playbook,
        :artifact_source_slug,
        :deploy_strategy,
        :health_check_strategy,
        :rollout_strategy,
        :port,
        :provisioned,
        :provisioned_at,
        :provisioning_error,
        :vm_ip,
        :release_module,
        :release_name,
        :network_id,
        :release_cookie,
        :project_type,
        :backend_release_name,
        :workspace_image_variant,
        :skip_env_regen,
        :discord_webhook_url,
        :discord_channel_id,
        :mission_group,
        :environment,
        :environment_of,
        :app_environment_name,
        :agent_query_enabled,
        :stack
      ]

      validate DatabaseRequiredForStack
      # B-5260: test/live environment rules.
      validate EnvironmentLink
      validate ProtectSystemProject
      # B-2: an invalid FLEET_SEED_JSON would fail the next boot.
      validate FleetSeedDeclaration

      change SyncIntentAfterProject
      # B-2479: record the write (names only) on the insight timeline.
      change {OpsCenter.Insight.Changes.EmitChange, kind: :config}
      change MaterializeCompositionAfterProject
      # B-36: a provisioned project's new names get a certificate request.
      change OpsCenter.Domain.Changes.RequestCertificates
    end

    # B-67: the display name only. A name is not part of the env surface, so
    # no SyncIntentAfterProject (no config hash recompute, no reconcile, no
    # restart) and none of :update's other after-actions. The :update
    # policies apply: a platform admin or an owner/admin member.
    # B-5423: the default assignee of tickets sent to this mission. Admin only
    # (`ticket_owner_id` is an operator-only field). Set it through
    # `OpsCenter.Planning.TicketOwner.set/3`, which checks the user.
    update :set_ticket_owner do
      accept [:ticket_owner_id]
    end

    update :rename do
      require_atomic? false
      accept [:name]
    end

    # B-5043: marks one of the platform's own projects and sets where it is
    # built from. Only Release.Bootstrap.register_platform/1 calls it.
    update :adopt_as_system do
      require_atomic? false
      accept [:repo, :branch]
      change set_attribute(:system, true)
      change SyncIntentAfterProject
    end

    read :by_slug do
      argument :slug, :string, allow_nil?: false
      get? true
      filter expr(slug == ^arg(:slug))
    end

    read :by_status do
      argument :status, :atom do
        allow_nil? false
        constraints one_of: [:running, :stopped, :deploying, :error]
      end

      filter expr(status == ^arg(:status))
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      # B-4846: :user sees every project only when USER_ROLE_SCOPE=fleet.
      authorize_if FleetOperator
      authorize_if relates_to_actor_via([:memberships, :user])
    end

    # B-5043: every applicable policy must pass, so this narrows the two
    # read/update policies: system projects are for platform admins only,
    # whatever membership or fleet scope a user has.
    policy action_type([:read, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(system == false)
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action_type(:update) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      # Project owners and admins can update project settings
      authorize_if expr(exists(memberships, user_id == ^actor(:id) and role in [:owner, :admin]))
    end

    # B-4846: a project owner/admin member edits the project's own settings,
    # not the fields that place it on the fleet or bind it to other tenants.
    # B-30: nor repo/branch: whoever sets them decides which code runs with the
    # project's secrets and database
    # (overlay, artifact source, cookie, target hosts, ...). Direct `config`
    # writes would also bypass set_config_key's secret-shape refusal.
    policy {OpsCenter.Access.Checks.ChangingAnyAttribute, attributes: @operator_only_fields} do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  # B-5396: sizes, the port and the health path reach the VM spec, the edge
  # and the health checker. Checked only when the field changes, so a mission
  # that already holds a bad value can still be edited to fix it.
  validations do
    validate numericality(:memory_mb, greater_than_or_equal_to: 1),
      where: [changing(:memory_mb)],
      message: "must be 1 or more"

    validate numericality(:disk_size_mb, greater_than_or_equal_to: 1),
      where: [changing(:disk_size_mb)],
      message: "must be 1 or more"

    validate numericality(:cpu_units, greater_than_or_equal_to: 1),
      where: [changing(:cpu_units)],
      message: "must be 1 or more"

    validate numericality(:port, greater_than_or_equal_to: 1, less_than_or_equal_to: 65_535),
      where: [changing(:port)],
      message: "must be between 1 and 65535"

    validate match(:health_path, ~r{\A/\S*\z}),
      where: [changing(:health_path)],
      message: "must start with / and contain no spaces"
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      # B-67: Ash trims and refuses an empty string; this bounds the length.
      constraints max_length: @name_max_length
    end

    attribute :slug, :string do
      allow_nil? false
      public? true
    end

    attribute :repo, :string do
      allow_nil? false
      public? true
    end

    attribute :branch, :string do
      default "main"
      public? true
    end

    attribute :domain, :string do
      allow_nil? false
      public? true
    end

    attribute :domains, {:array, :string} do
      default []
      public? true
      description "Additional domains routed to this project (primary domain is :domain)"
    end

    attribute :system, :boolean do
      default false
      allow_nil? false
      public? true

      description "One of the platform's own projects (OpsCenter, builder, host agent): visible to admins only, cannot be deleted."
    end

    # Mission group (product family) this mission belongs to — the slug of the
    # family, e.g. "ops_center" or "app_a". Nullable free string (mirrors
    # BacklogItem.family, B-308): a mission belongs to one family; ungrouped
    # missions stay nil. Drives Mission Control collapsing (B-310) + the middle
    # memory scope tier (B-309). NOT part of the env/secret surface, so it does
    # not affect ProjectIntent.desired_config_hash.
    # B-5260 (B-5259 design): which environment of a product this project is.
    # nil = not part of a test/live pair (every project before B-5260, and the
    # platform's own). B-57: for laravel/php_plain it picks APP_ENV (test →
    # "staging" or app_environment_name; live/nil → "production"), so it is
    # part of the env surface and the config hash for those stacks.
    attribute :environment, :atom do
      public? true
      constraints one_of: [:test, :live]

      description "Environment of a product: :test, :live, or nil when the project is not part of a test/live pair."
    end

    # B-5260: on a live project, the slug of its test project (nil for a live
    # project without one). Validated by EnvironmentLink; unique per test.
    attribute :environment_of, :string do
      public? true
      description "On a live project: the slug of its test project."
    end

    # B-57: the APP_ENV a test project runs as, when the app's own convention
    # isn't "staging" (e.g. Horizon environments keyed on "stage"). Only
    # allowed on a :test project (EnvironmentLink); live and unset projects
    # always run as "production".
    attribute :app_environment_name, :string do
      public? true

      description "On a test project: the APP_ENV name it runs as (default \"staging\"). Lowercase, max 32."
    end

    # B-5423: the user tickets sent to this mission go to by default. A column
    # and not a `config` key: config is exported to the guest and hashed. A
    # user id only, no foreign key; an owner who is gone or inactive is skipped.
    attribute :ticket_owner_id, :uuid do
      public? true

      description "User id of the mission's ticket owner: the default assignee of tickets sent to it."
    end

    attribute :mission_group, :string do
      public? true

      description "Product-family slug this mission belongs to (nil = ungrouped). Display name titleizes from the slug."
    end

    # Nullable since B-4732: database-free stacks (:static, :custom
    # without a DB) have none. DatabaseRequiredForStack enforces presence
    # for every stack that boots against a database.
    attribute :database_name, :string do
      public? true
    end

    # B-4732: framework profile. Drives EnvBuilder's env generation, the
    # builder's pipeline selection, and guest runtime expectations.
    # :phoenix is the default every pre-profile project already is.
    attribute :stack, :atom do
      constraints one_of: [
                    :phoenix,
                    :otp,
                    :laravel,
                    :php_plain,
                    :nextjs,
                    :flask,
                    :static,
                    :custom
                  ]

      default :phoenix
      allow_nil? false
      public? true

      description "Framework profile: phoenix|otp (Elixir), laravel|php_plain (PHP), nextjs (Node), flask (Python), static, custom (BYO contract)"
    end

    attribute :memory_mb, :integer do
      default 512
      public? true
    end

    # B-055: target rootfs disk size in MB. Sent to the build agent in the
    # claim response so it sizes the ext4 image accordingly. Default 512
    # matches the legacy runtime-base.ext4 size.
    attribute :disk_size_mb, :integer do
      default 512
      public? true
    end

    # B-057: persistent sidecar volume path. When set, the reconciler's
    # Fusebox actuator passes this as `:sidecar_drive` so the volume is attached
    # (as /dev/vdb, e2fsck-checked) on every swap, and the project switches to
    # RECREATE-SWAP — the single RW volume must never be double-mounted, so the
    # old VM is stopped before the new one starts. Replaces the prior hardcoded
    # slug check in the actuator (no hardcoded project slug checks).
    #
    # Users:
    #   * build_agent      — the asdf/git/mix build cache zvol (manifest §1.3).
    #   * app_a_ingest — the parse scratch zvol (B-203), keeping multi-GB
    #     staged downloads off the rootfs (2026-06-15 DB read-only incident).
    #
    # Coupling note: a set sidecar_path also makes the Loop evaluate
    # `build_in_flight?/0` on the rare `:down` recreate path (B-122 #1). That
    # check is builder-global, so for a non-builder sidecar project the only
    # effect is a recreate possibly deferred to the next tick while build_agent
    # is mid-build — benign (recovery delayed, never wrong). nil = no sidecar.
    attribute :sidecar_path, :string do
      public? true
    end

    attribute :cpu_units, :integer do
      default 1
      public? true
    end

    attribute :health_path, :string do
      default "/health"
      public? true
    end

    # DEPRECATED (B-673). Imperative-pipeline-era field. It has NO writer in the
    # declarative control plane: the reconciler never sets it, and ProvisionWorker
    # only flips `provisioned`. So it is frozen at `:stopped` (the default) for
    # every reconciler-managed project regardless of whether VMs are running —
    # which is exactly why coding_agent + app_b read `stopped` while
    # heartbeating. Do NOT key any logic off it (manifest §1.4: running-ness is
    # self-reported via replica_states, one writer). Use the `running?` calculation
    # / `live_replica_count` aggregate, or FleetStatus (replica_states truth),
    # instead. Kept only for backward-compat of the settings UI + `by_status` read.
    attribute :status, :atom do
      constraints one_of: [:running, :stopped, :deploying, :error]
      default :stopped
      public? true
    end

    attribute :config, :map do
      default %{}
      public? true
    end

    # B-396 (manifest §1.7 / §5.1 #32): declarative VM-placement composition.
    # A list of role-specs that the composition expander (B-396 part 2a) turns
    # into the desired `Placement` set. Each role-spec is a map:
    #
    #   %{"name" => "ingest", "role" => "ingest", "servers" => ["server4"],
    #     "caps" => ["parse"], "cpu_units" => 4, "memory_mb" => 16384,
    #     "disk_size_mb" => 20480, "sidecar_path" => "...",
    #     "desired_version" => nil, "version_pinned" => true, "config" => %{...}}
    #
    # `servers` is the explicit host binding (B-405 will replace it with
    # count+constraint + a scheduler that fills `Placement.server_name`). Every
    # field except name/role/servers falls back to the Project / ProjectIntent
    # at read time via `Placements` — an empty composition means "no placements,
    # full fallback", so introducing this attribute changes nothing.
    # B-2493: how much this project matters when ranking situations (scorer
    # `importance` factor). Not part of the env/config hash.
    attribute :importance, :atom do
      constraints one_of: [:critical, :standard, :low]
      default :standard
      allow_nil? false
      public? true
    end

    # B-3236: who the project serves, which decides what its traffic page shows
    # (OpsCenter.Traffic): `:internal` — our own tooling, ranked by where the
    # request time goes so we know what to optimise; `:public` — a product with
    # users, shown as visitors, sources and countries. Display only: it exposes
    # nothing and, like `importance`, is not part of the env/config hash.
    # Default `:public` because a new tenant is almost always a product.
    attribute :audience, :atom do
      constraints one_of: [:internal, :public]
      default :public
      allow_nil? false
      public? true
    end

    attribute :composition, {:array, :map} do
      default []
      public? true

      description "Declarative VM-placement role-specs; expanded into the desired Placement set (B-396)."
    end

    attribute :target_servers, {:array, :string} do
      # NO default. It used to be `["server1"]` — a host decommissioned 2026-06-17
      # (B-168) — so every project created without explicit targets was born
      # pointing at a machine that does not exist. The `servers` row is retained
      # deliberately (marked `:offline` + `decommissioned_on`, see
      # `Release.@decommissioned_servers`), but nothing should ever newly REFER to
      # it, and a default is the one thing that can mint a reference on its own.
      #
      # Left nil rather than defaulted to the live fleet: `configured_servers/0`
      # is server4-7 including the build hosts, which is wrong for a web project,
      # so any blanket guess is wrong in some direction. Callers that need a list
      # fall back to the live fleet explicitly (`FirecrackerManager.configured_servers/0`);
      # nil means "not stated", which is honest, and `[]` is avoided because an
      # empty desired set carries decommission semantics in the reconciler.
      public? true

      description ~s{List of server names to deploy to (e.g. ["server4", "server5"]). No default — state it explicitly.}
    end

    attribute :playbook, :string do
      default "deploy-project.yml"
      public? true
    end

    attribute :artifact_source_slug, :string do
      description """
      B-193 (one-build-two-intents): when set, this project does NOT build its own
      artifacts — it reuses the artifacts of the project with this slug. On that
      source project's BuildArtifact reaching :ready, OpsCenter mirrors a sibling
      BuildArtifact row here (MirrorArtifactToDependents); the fusebox side hardlinks
      the source slug's tarball under this slug at apply time. Used by
      `app_a_ingest` (reuses `app_a`), which is also version_pinned (B-192)
      so it advances deliberately, not on every source build. Nil = builds its own.
      """

      public? true
    end

    attribute :deploy_strategy, :atom do
      constraints one_of: [
                    :self_deploy,
                    :rolling,
                    :blue_green,
                    :canary,
                    :hot_upgrade,
                    :bare_metal,
                    :build_agent_update,
                    :vm_swap
                  ]

      default :self_deploy
      public? true
    end

    # B-126: how the phased swap's phase-2 gate (`swap_health_check_new`)
    # decides the new VM is healthy.
    #   :http      — Fusebox probes the VM's HTTP `/health` on `port` (default).
    #   :heartbeat — pass on the in-VM heartbeat instead: the replica reports
    #                `observed_version == target` + `health == :ok` + a fresh
    #                heartbeat. For pull-mode VMs with NO inbound HTTP server
    #                (build_agent: a builder on `port` 4001 with nothing
    #                listening), the HTTP probe can never pass, so the swap
    #                rolls back forever and the VM must run paused. Heartbeat
    #                strategy lets such a project converge unpaused while still
    #                catching a genuinely-dead VM (no fresh `:ok` heartbeat →
    #                gate fails → rollback after grace).
    attribute :health_check_strategy, :atom do
      constraints one_of: [:http, :heartbeat]
      default :http
      allow_nil? false
      public? true
    end

    # B-387: how the reconciler reaps the OLD VM at the end of a swap.
    #   * `:standard` — reap after the fixed `:swap_drain` cool-down (default;
    #     every project today).
    #   * `:drain_when_idle` — hold `:swap_reap_old` (decision `:swap_wait_idle`)
    #     until the outgoing VM self-reports `drain_safe` (it sees the reflected
    #     `desired_version` ≠ its hash, pauses heavy work via ops_center_runtime, and
    #     reports idle), bounded by a max-drain timeout. Replaces the manual
    #     `version_pinned` "advance the pin between runs" toil for Oban backends
    #     so a deploy never interrupts an in-flight job.
    attribute :rollout_strategy, :atom do
      constraints one_of: [:standard, :drain_when_idle]
      default :standard
      allow_nil? false
      public? true
    end

    attribute :port, :integer do
      default 4000
      public? true
    end

    attribute :provisioned, :boolean do
      default false
      public? true
    end

    attribute :provisioned_at, :utc_datetime do
      public? true
    end

    # B-1: why the last provisioning attempt failed or was refused (nil after
    # a success). The step log is only broadcast, so without this a failure
    # cannot be explained afterwards. Never holds a secret value.
    attribute :provisioning_error, :string do
      public? true
    end

    attribute :vm_ip, :string do
      public? true
    end

    attribute :release_module, :string do
      public? true
      description "Elixir release module for migrations (e.g. StrategicChangeEngine.Release)"
    end

    attribute :release_name, :string do
      public? true

      description "OTP release binary name if different from slug"
    end

    attribute :network_id, :integer do
      public? true
      description "Unique cluster network ID (1-255) for VXLAN overlay and subnet allocation"
    end

    attribute :cluster_bridge_name, :string do
      public? true
      description "Override cluster bridge name (default: br-<slug with _ replaced by ->)"
    end

    attribute :release_cookie, :string do
      public? true
      # B-2018: a credential — whoever holds it can join the node and run code.
      # Never selected by the MCP tools (OpsCenter.Domain.@mcp_project_fields).
      sensitive? true
      description "Erlang distribution cookie for cluster authentication (per-project)"
    end

    attribute :project_type, :atom do
      constraints one_of: [:standard, :umbrella]
      default :standard
      public? true
      description "Project structure type — umbrella projects build multiple releases"
    end

    attribute :backend_release_name, :string do
      public? true

      description "Secondary release name for umbrella projects"
    end

    attribute :workspace_image_variant, :string do
      public? true
      description "Image variant from image-manifest.yml to build (e.g. 'base', 'dev')"
    end

    attribute :skip_env_regen, :boolean do
      default false
      public? true

      description "When true, ops_center skips env file regeneration (env managed externally, e.g. by Ansible)"
    end

    attribute :use_cluster_ip, :boolean do
      default false
      public? true

      description "When true, HAProxy routes to the VXLAN cluster IP (hash-derived). When false, uses legacy fc-bridge/DNAT URLs. New projects should set this to true; existing projects must be re-deployed before enabling."
    end

    # B-527: opt-in allow-list gate for the agent read-only DB-query capability
    # (manifest §2.11/§3.7, docs/project-db-query.md). When true,
    # OpsCenter.Infrastructure.ProjectQuery will dial this project's DB as the
    # `<slug>_ro` role for SELECT-only queries; when false (default), the broker
    # refuses before opening any connection. This is the "certain DBs only" fence
    # expressed as data. ops_center itself must never be enabled (control-plane
    # secrets/users) — ProjectQuery hard-refuses that slug regardless of the flag.
    attribute :agent_query_enabled, :boolean do
      default false
      public? true

      description "When true, agents may run read-only SELECT queries against this project's DB over MCP (via the <slug>_ro role). Default false; the broker refuses disabled projects before connecting. ops_center is never eligible."
    end

    attribute :discord_webhook_url, :string do
      public? true
      sensitive? true
      description "Discord webhook URL for deploy and agent notifications"
    end

    attribute :discord_channel_id, :string do
      public? true
      description "Discord channel ID for notify-tier alerts"
    end

    timestamps()
  end

  relationships do
    has_many :vms, OpsCenter.Domain.Vm
    has_many :deployments, OpsCenter.Domain.Deployment
    has_many :releases, OpsCenter.Domain.Release
    has_many :memberships, OpsCenter.Domain.ProjectMembership
    has_many :build_jobs, OpsCenter.Domain.BuildJob
    has_many :health_checks, OpsCenter.Domain.HealthCheck
    has_many :metrics, OpsCenter.Domain.Metric
    has_many :alerts, OpsCenter.Domain.Alert
    has_many :alert_notifications, OpsCenter.Domain.AlertNotification
    has_many :maintenance_windows, OpsCenter.Domain.MaintenanceWindow
    has_many :container_bindings, OpsCenter.Domain.ContainerBinding
    # B-673: observed replicas (heartbeat truth). The source of "is it running",
    # replacing the dead `status` field — see the `running?` calculation.
    has_many :replica_states, OpsCenter.Domain.ReplicaState
    belongs_to :database, OpsCenter.Domain.Database
  end

  calculations do
    calculate :running?,
              :boolean,
              expr(live_replica_count > 0) do
      description "True when at least one replica is heartbeating up. The truthful successor to `status` (B-673)."
    end

    calculate :mcp_config, :map, OpsCenter.Domain.Project.McpConfig do
      public? true

      description "Project.config with secret-shaped values redacted — what the MCP tools return instead of the raw config (B-2018)."
    end
  end

  # B-673: derived running-truth from replica_states (heartbeat), NOT the stale
  # imperative-era `status` attribute (which has no writer in the declarative
  # control plane — see its deprecation note). Opt-in loads (`load: [:running?]`),
  # so the hot Project read is unchanged unless a caller asks for the truth.
  aggregates do
    count :live_replica_count, :replica_states do
      description "Count of this project's replicas currently up (health ok/degraded/divergent) per heartbeat truth."
      filter expr(health in [:ok, :degraded, :divergent])
    end
  end

  identities do
    identity :unique_slug, [:slug]
    # B-5260: a test project has at most one live project.
    identity :unique_environment_of, [:environment_of]
  end
end

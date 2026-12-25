defmodule OpsCenter.Domain.FleetControl do
  @moduledoc """
  Operator control-plane WRITE surface over MCP (admin-gated). Sibling of
  `OpsCenter.Domain.FleetStatus` (the read side).

  These are the recurring manual control-plane operations that, until now, meant
  dropping to raw SQL / `rpc` on the Patroni leader: re-pinning a project's
  `desired_version` (the canonical "advance the example_app_ingest pin" move),
  pausing/resuming the reconciler for a project, poking a global re-evaluation,
  and recycling a stale VM (`fusebox-ctl stop` → reconciler self-heal). Codifying
  them as tools removes the foot-guns of hand-written SQL (wrong table, leader vs
  replica, forgetting the PubSub poke) and gives an audit trail.

  Every action defers to the existing control plane — it never bypasses the
  reconciler:

    * `repin_project`  → `ProjectIntent` `:update` (fires `BroadcastIntentChange`,
      the reconciler converges to the new `desired_version`). Manifest §2.5
      operator lever.
    * `pause_project` / `resume_project` → `ProjectIntent` `:pause` / `:resume`.
    * `reevaluate`     → `Reconciler.Loop.reevaluate_all/0`.
    * `recycle_vm`     → fusebox `stop_vm_for_version` for the observed hash on a
      server, then `reevaluate_all/0` so the reconciler recreates the VM at
      `desired_version`. This is the documented stale-VM / false-convergence
      recovery, and the live replacement for the retired `start_vm`/`stop_vm`/
      `restart_vm` tools (B-340), which acted on the dead consul `vms` table.

  No data layer. Admin-only: the policy authorizes solely on
  `platform_role == :admin`, so although these tools are exposed on `/mcp` (like
  the planning-store writes), a non-admin key is rejected at the action.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias Ash.Error.Forbidden
  alias OpsCenter.ControlPlane.BuildIntake
  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: FuseboxActuator
  alias OpsCenter.ControlPlane.Reconciler.Loop
  alias OpsCenter.ControlPlane.SyncIntent
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.SecretShape
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Environments
  alias OpsCenter.Infrastructure.AnsibleDatabases
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Infrastructure.ProvisioningGate
  alias OpsCenter.Infrastructure.SshProvisioner
  alias OpsCenter.Jobs.ProvisionWorker

  require Ash.Query
  require Logger

  @stop_timeout 30_000
  # A replica counts as serving only with a heartbeat this fresh (matches the
  # B-1609 VmRecycle peer-freshness bound).
  @serving_fresh_seconds 5 * 60

  # B-389 — a config value is "secret-shaped" if its KEY name reads as a secret
  # or its VALUE looks like a credential (OpsCenter.Domain.SecretShape). Tier-3
  # `Project.config` is plaintext behaviour/roles/toggles ONLY; a secret-shaped
  # value is refused → set_secret, and redacted wherever config is rendered.

  # B-5130: bounds for set_project_resources (sanity limits, not a capacity
  # check; the host's own headroom checks still apply at VM start).
  @cpu_range 1..32
  @memory_range 128..131_072
  @disk_range 512..262_144
  @resource_fields [:cpu_units, :memory_mb, :disk_size_mb]
  # B-18: a sidecar is a host zvol with plain path segments, at least pool/name.
  @sidecar_re ~r{\A/dev/zvol/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+\z}

  actions do
    action :repin_project, :string do
      description "Advance a project's pinned deploy version: sets ProjectIntent.desired_version to a ready build artifact and lets the reconciler converge. The canonical 'advance the example_app_ingest pin' / manual-rollback move. `version` accepts a full artifact hash or a unique short prefix (e.g. the 12-char hash from deployment_status). Does NOT change the version_pinned flag."

      argument :project, :string do
        allow_nil? false
        description "Project slug (e.g. \"example_app_ingest\")."
      end

      argument :version, :string do
        allow_nil? false

        description "Target artifact hash (full sha256, or a unique prefix) — must be a `ready` build artifact for this project."
      end

      run fn input, _context ->
        repin_project(input.arguments.project, input.arguments.version)
      end
    end

    action :pin_role, :string do
      description "Pin or unpin ONE role (composition entry) of a project, so a long-running job on that VM survives deploys while the project's other roles keep tracking main. `repin_project` is project-WIDE and would freeze customer-facing roles too; this is the surgical version. Writes `version_pinned` on the named composition entry — the durable home, because the composition expander re-derives placements from the spec and would clobber a pin written straight onto a Placement row. Unpinning lets the role converge on the next reconcile."

      argument :project, :string do
        allow_nil? false
        description "Project slug (e.g. \"example_app\")."
      end

      argument :role, :string do
        allow_nil? false

        description ~s{Composition entry NAME, not the role field — e.g. "compute", "ingest", "build", "parse", "default". example_app has two entries whose `role` is "parse" (parse on server7, compute on server6), so the name is what disambiguates.}
      end

      argument :pinned, :boolean do
        allow_nil? false
        description "true to freeze this role at its current artifact; false to resume tracking."
      end

      run fn input, _context ->
        pin_role(input.arguments.project, input.arguments.role, input.arguments.pinned)
      end
    end

    action :pause_project, :string do
      description "Pause the reconciler for a project (ProjectIntent.paused = true): no swaps, no self-heal, until resumed. The operator escape hatch for actively-developed or wedged projects."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      run fn input, _context -> set_paused(input.arguments.project, true) end
    end

    action :resume_project, :string do
      description "Resume the reconciler for a project (ProjectIntent.paused = false)."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      run fn input, _context -> set_paused(input.arguments.project, false) end
    end

    action :reevaluate, :string do
      description "Force an immediate reconciler re-evaluation of every (project, server) pair, bypassing the debounce. Use after a manual control-plane change, or to nudge a project out of a stuck state. Idempotent."

      run fn _input, _context ->
        case dispatch_reevaluate() do
          :ok ->
            {:ok, "reconciler reevaluate_all dispatched"}

          {:error, :reconciler_not_running} ->
            {:error, "reconciler loop is not running on this node"}
        end
      end
    end

    action :recycle_vm, :string do
      description "Recycle a project's VM on one server: stops the running VM via fusebox, then triggers a reconciler re-evaluation so it is recreated at desired_version. The documented recovery for a stale / false-converged / crash-looping VM (the live replacement for the retired stop_vm/restart_vm tools). Brief 503 risk on that server while it recreates."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :server, :string do
        allow_nil? false

        description "Server name (e.g. \"server4\") — only this server's VM is recycled, to bound the blast radius."
      end

      argument :placement, :string do
        allow_nil? true

        description "Placement name (e.g. \"compute\") when the project has several placements on this server. Omit when there is exactly one — ambiguous calls refuse with the candidate list rather than guess (B-1870)."
      end

      argument :force, :boolean do
        allow_nil? true
        default false

        description "Override the B-1883 serving-continuity fence. A HEALTHY VM is refused while the project has a swap in flight, or when no other server has a healthy replica of the placement — stopping it can strand the project (2026-10-10 other_app rollout deadlock). Unhealthy VMs are never fenced. Pass true only as a deliberate human decision."
      end

      run fn input, _context ->
        recycle_vm(
          input.arguments.project,
          input.arguments.server,
          input.arguments[:placement],
          input.arguments[:force] == true
        )
      end
    end

    # --- B-389: env / config / secret-binding surface -----------------------
    # Three tiers (moduledoc): Tier 3 = plaintext behaviour config (Project.config),
    # Tier 2 = boot/run secret *mappings* (ContainerBinding — value stays encrypted,
    # delivered via the token-gated sealed bundle), Tier 1 = the app's own cloaked
    # API-key store (never ops_center). Security is NEVER a plaintext env var.

    action :regen_env, :string do
      description "Recompute a project's desired_config_hash (SyncIntent) so the reconciler runs a B-175-safe apply_config — the clean replacement for an SSH rpc of SyncIntent.sync_for_project. Omit `project` to regen every project. Reports the new hash + whether it changed; never writes an env file directly."

      argument :project, :string do
        allow_nil? true
        description "Project slug. Omit to recompute every project."
      end

      run fn input, _context -> regen_env(input.arguments[:project]) end
    end

    action :set_config_key, :string do
      description "Set ONE plaintext behaviour/role/toggle env var in Project.config (Tier 3 — e.g. APP_CAPS=parse) and fire the config-hash recompute. REFUSES a secret-shaped value (API key / password / token / salt / private key / credentialed URL): security never lives in a plaintext env var — use set_secret. Tier-3 values are safe in logs + git diffs by definition."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :key, :string do
        allow_nil? false
        description "Env var name (a behaviour/role/toggle — NOT a secret)."
      end

      argument :value, :string do
        allow_nil? false

        description "Plaintext value. Must NOT be a secret; the action refuses secret-shaped values."
      end

      run fn input, _context ->
        set_config_key(input.arguments.project, input.arguments.key, input.arguments.value)
      end
    end

    action :delete_config_key, :string do
      description "Remove a plaintext key from Project.config (Tier 3) and recompute the config hash."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :key, :string do
        allow_nil? false
        description "Env var name to remove."
      end

      run fn input, _context ->
        delete_config_key(input.arguments.project, input.arguments.key)
      end
    end

    action :set_binding, :string do
      description ~s{Map an env var to an ops_center-stored secret (Tier 2): env_key -> (secret_service, secret_key). Takes NO secret value — the value already lives encrypted; this only wires the mapping. via="bundle" (default) delivers it through the token-gated sealed bundle at boot (off disk); "env_file" writes it on disk. Bootstrap vars (OPS_CENTER_URL, RELEASE_NODE, ...) are validated to env_file. Fires the config-hash recompute. An existing binding for the env var is updated in place: this activates a binding staged by set_secret.}

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :env_key, :string do
        allow_nil? false
        description "Env var name the app reads (e.g. POSTMARK_API_KEY)."
      end

      argument :secret_service, :string do
        allow_nil? false
        description "Secret store service namespace (e.g. \"email\")."
      end

      argument :secret_key, :string do
        allow_nil? false
        description "Secret store key within the service (e.g. \"postmark\")."
      end

      argument :via, :string do
        allow_nil? true

        description ~s{Delivery: "bundle" (token-gated sealed bundle at boot, off disk — default for a new binding, for secrets) or "env_file" (on disk). Omitted on an existing binding: its delivery is kept.}
      end

      run fn input, _context ->
        a = input.arguments
        set_binding(a.project, a.env_key, a.secret_service, a.secret_key, Map.get(a, :via), true)
      end
    end

    action :remove_binding, :string do
      description "Remove the ContainerBinding for an env var on a project (Tier 2 mapping). The underlying secret value is untouched. Fires the config-hash recompute."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :env_key, :string do
        allow_nil? false
        description "Env var name whose binding to remove."
      end

      run fn input, _context ->
        remove_binding(input.arguments.project, input.arguments.env_key)
      end
    end

    action :stage_secret, :string do
      description "Provision a Tier-2 secret the RIGHT way. This tool has NO value parameter — a secret value can never pass through MCP or an agent transcript. It stages the env->secret binding as INACTIVE (no deploy, no broken boot) and returns step-by-step UI guidance for a human to set the value in ops-center (Settings -> Secrets); then set_binding with the same arguments activates it. Reach for this whenever you are tempted to put a key/password/token/salt into env config."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :env_key, :string do
        allow_nil? false
        description "Env var name the app will read (e.g. POSTMARK_API_KEY)."
      end

      argument :secret_service, :string do
        allow_nil? false
        description "Secret store service namespace to file the value under (e.g. \"email\")."
      end

      argument :secret_key, :string do
        allow_nil? false
        description "Secret store key within the service (e.g. \"postmark\")."
      end

      argument :via, :string do
        allow_nil? false
        default "bundle"

        description ~s{Delivery path once the value is set: "bundle" (default, off-disk) or "env_file".}
      end

      argument :purpose, :string do
        allow_nil? true

        description "Optional note on what the secret is for (recorded on the binding description)."
      end

      run fn input, _context ->
        a = input.arguments
        stage_secret(a.project, a.env_key, a.secret_service, a.secret_key, a.via, a[:purpose])
      end
    end

    action :get_env, :string do
      description "Render a project's effective env surface to review before/after a change: Tier-3 plaintext Project.config (shown in full — not secret) + Tier-2 secret bindings (env_key -> service/key, via, active/staged) with secret values FINGERPRINTED, never decrypted. Read-only, admin-gated."

      argument :project, :string do
        allow_nil? false
        description "Project slug."
      end

      argument :server, :string do
        allow_nil? true

        description "Optional server name (reserved; config + bindings are server-independent today)."
      end

      run fn input, _context ->
        get_env(input.arguments.project, input.arguments[:server])
      end
    end

    # --- B-5108: add, provision and build a tenant project ------------------

    action :add_project, :string do
      description "Add a tenant project (B-5108): creates the Project row with a narrow set of fields. Internal fields (vm_ip, network_id, release_cookie) are set by provisioning, not here. Follow with provision_project (inside a break-glass window) and build_project."

      argument :slug, :string,
        allow_nil?: false,
        description: "Lowercase identifier: letters, digits, - or _ (max 63). Also the database name."

      argument :name, :string, allow_nil?: false, description: "Display name."

      argument :repo, :string,
        allow_nil?: false,
        description: "Git URL the builder clones, e.g. git@github.com:org/app.git."

      argument :stack, :string,
        allow_nil?: false,
        description: "Stack profile: phoenix, otp, laravel, php_plain, nextjs, flask or static (docs/profiles.md)."

      argument :target_servers, {:array, :string},
        allow_nil?: false,
        description: "Registered server names to run on, e.g. [\"server1\"]."

      argument :branch, :string,
        default: "main",
        description: "Branch or tag the project follows."

      argument :port, :integer, default: 4000, description: "Port the app listens on in its VM."
      argument :memory_mb, :integer, description: "VM memory in MB (stack default when omitted)."
      argument :cpu_units, :integer, description: "VM vCPUs (stack default when omitted)."
      argument :domain, :string, description: "Public domain, if any."

      argument :environment, :string,
        description:
          ~s(B-5260: "test" or "live" when the project is one environment of a product; omit otherwise. A live project may stand alone; link it to its test project with link_environments.)

      argument :app_environment_name, :string,
        description:
          ~s(B-57: with environment "test", the APP_ENV name the app expects instead of "staging". Lowercase, max 32.)

      run fn input, _context -> add_project(input.arguments) end
    end

    action :register_host_grant, :string do
      description ~s{B-39: seat a host's own internal-API credential from the SHA-256 hex of its token (admin). OpsCenter never sees the plaintext; the deployment's secret store holds it and the host role delivers it. The same hash again changes nothing; a new hash re-keys the seat and the old token stops working.}

      argument :server, :string, allow_nil?: false, description: "Registered server name."

      argument :token_sha256, :string,
        allow_nil?: false,
        description: "SHA-256 of the host's token, 64 lowercase hex characters. Never the token itself."

      run fn input, context -> register_host_grant(input.arguments, context.actor) end
    end

    action :set_project_environment, :string do
      description ~s{Mark an existing project as the test or live environment of a product, or neither (B-57). For laravel and php_plain it sets APP_ENV: a test project runs as "staging" (or its name), live and unset as "production"; the change rolls out like any config change. Refused when it would break a test/live link (unlink_environments first). Leaving test clears the name. Audited (OperatorAction project_environment_set).}

      argument :project, :string, allow_nil?: false, description: "Project slug."

      argument :environment, :string,
        allow_nil?: true,
        description: ~s("test", "live", or null for a project that is not part of a test/live pair.)

      argument :name, :string,
        allow_nil?: true,
        description:
          ~s{Only with environment "test": the APP_ENV name the app expects instead of "staging" (e.g. "stage" when its Horizon environments are keyed on it). Lowercase letters, digits, - or _, max 32.}

      run fn input, context -> set_project_environment(input.arguments, context.actor) end
    end

    action :link_environments, :string do
      description "Link a test project and a live project of one product (B-5260): both show on one mission page, and live builds nothing itself. It runs test's builds (artifact_source_slug) with its version pinned, so it only moves on a deliberate repin. Idempotent. Refused when either project is already the other environment, test already has another live project, or live builds from a third project."

      argument :test, :string, allow_nil?: false, description: "Slug of the test project."
      argument :live, :string, allow_nil?: false, description: "Slug of the live project."

      run fn input, _context -> link_environments(input.arguments) end
    end

    action :refresh_test_from_live, :string do
      description "File an approval to refresh a test project's database from its live project, anonymised (B-5264). project: the test or the live slug of a linked pair. Refused unless both are MySQL/MariaDB, use separate databases, and the rules (.opscenter/anonymise.yml of live's build) cover every personal column. Nothing changes until a person approves it on /approvals; then live is dumped (from a replica when there is one) into a scratch database, anonymised, verified and swapped into test, and test's migrations run."

      argument :project, :string,
        allow_nil?: false,
        description: "Slug of the test or live project."

      run fn input, context -> refresh_test_from_live(input.arguments, context.actor) end
    end

    action :promote_to_live, :string do
      description "File an approval to move a live project to a build its test project ran healthily (B-5262). version: a build hash or unique prefix; omitted, test's newest. Refused when the build never converged on test, or when live lacks a secret test has (or has it inactive). Nothing changes until a person approves it on /approvals; then live is repinned to that build. Rolling back is promoting an older build."

      argument :project, :string, allow_nil?: false, description: "Slug of the live project."

      argument :version, :string,
        allow_nil?: true,
        description: "Build hash or unique prefix test ran; omit for test's newest."

      run fn input, context -> promote_to_live(input.arguments, context.actor) end
    end

    action :unlink_environments, :string do
      description "Remove the link between a live project and its test project (B-5260). Both keep their environment; live stops using test's builds (artifact_source_slug cleared) and keeps its version pin."

      argument :live, :string, allow_nil?: false, description: "Slug of the live project."

      run fn input, _context -> unlink_environments(input.arguments) end
    end

    action :provision_project, :string do
      description "Provision a project added with add_project (B-5108): database role and database, PgBouncer, cluster network, encrypted app secrets and their bindings. Host-privileged, so it runs only while a break-glass window is open (PROVISIONING_BREAK_GLASS_UNTIL); otherwise it is refused and logged. Optional pg_extensions from an allowlist are created in the new database."

      argument :project, :string, allow_nil?: false, description: "Project slug."

      argument :pg_extensions, {:array, :string},
        default: [],
        description:
          "Postgres extensions to create in the project's database. Allowed: vector, pg_trgm, citext, pgcrypto, hstore, uuid-ossp."

      run fn input, context -> provision_project(input.arguments, context.actor) end
    end

    action :setup_github, :string do
      description "Set up or check a project's GitHub integration through the connected GitHub account (B-24): a read-only deploy key the build agent clones with, and the push webhook. Safe to run again: what exists is kept. rotate_key adds a new key and keeps the old one; prune_previous then removes old OpsCenter keys. Keys added by hand are listed, never removed. Needs GitHub connected under Settings with an account that is admin on the repo."

      argument :project, :string, allow_nil?: false, description: "Project slug."

      argument :rotate_key, :boolean,
        default: false,
        description:
          "Add a new deploy key (and a new webhook secret); the previous OpsCenter key stays until prune_previous."

      argument :prune_previous, :boolean,
        default: false,
        description:
          "Remove OpsCenter deploy keys other than the current one (after a rotation, once a build has used the new key)."

      argument :webhook, :boolean,
        description:
          "Also ensure a per-repo push webhook (builds start on pushes to the project's branch). Default: yes, unless the GitHub App's webhook delivers pushes (B-5295)."

      run fn input, _context -> setup_github(input.arguments) end
    end

    action :build_project, :string do
      description "Queue a build of one commit (B-5108), through the same intake as the GitHub webhook. For installs without a GitHub connection, where nothing else starts a build. Args: project, sha (full 40-hex commit), ref (the branch or tag it belongs to). Watch it with active_builds."

      argument :project, :string, allow_nil?: false, description: "Project slug."

      argument :sha, :string,
        allow_nil?: false,
        description: "Full 40-character lowercase commit sha."

      argument :ref, :string,
        allow_nil?: false,
        description: "Branch or tag the commit belongs to."

      run fn input, _context -> build_project(input.arguments) end
    end

    # --- B-5130: VM resources ------------------------------------------------

    action :set_project_resources, :string do
      description "Change a project's VM resources (B-5130): cpu_units, memory_mb, disk_size_mb and/or sidecar_path (B-18). Bounded; disk is grow-only (fusebox never shrinks an image). Writes through the same Project update as the settings form, so the next VM start or swap uses the new values. Returns old -> new per field."

      argument :project, :string, allow_nil?: false, description: "Project slug."

      argument :cpu_units, :integer, description: "VM vCPUs, #{@cpu_range.first}..#{@cpu_range.last}."

      argument :memory_mb, :integer, description: "VM memory in MB, #{@memory_range.first}..#{@memory_range.last}."

      argument :disk_size_mb, :integer,
        description: "Root disk in MB, #{@disk_range.first}..#{@disk_range.last}; may only grow."

      argument :sidecar_path, :string,
        description:
          "B-18: host zvol attached as the VM's /dev/vdb (e.g. /dev/zvol/rpool/agent/home), or \"none\" to detach. Refused if another project uses it. The guest mounts it at SIDECAR_MOUNT (set_config_key)."

      run fn input, _context -> set_project_resources(input.arguments) end
    end

    # --- B-67: display name ------------------------------------------------------

    action :rename_project, :string do
      description "Change a project's display name (B-67): admin or the project's owner. Only `name` changes (trimmed, 1..100 characters, Project.name_max_length/0): the config hash is not recomputed and nothing restarts or reconciles. Audited (OperatorAction project_renamed). Returns old -> new."

      argument :project, :string, allow_nil?: false, description: "Project slug."

      # Not allow_nil? false: an empty name gets the tool's own message, and
      # trim?/allow_empty? keep the raw value so the action decides.
      argument :name, :string,
        constraints: [trim?: false, allow_empty?: true],
        description: "New display name, 1..100 characters after trimming."

      run fn input, context -> rename_project(input.arguments, context.actor) end
    end
  end

  policies do
    # B-67: rename_project is for a project's owner too: a platform admin or
    # an owner/admin member of the named project. The write then goes through
    # Project :rename with the caller as actor, so the Project update policy
    # checks it again.
    bypass action(:rename_project) do
      authorize_if OpsCenter.Access.Checks.ProjectManagerArg
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  defp register_host_grant(args, actor) do
    who = if actor, do: Map.get(actor, :email), else: "system"

    case CapabilityGrants.register_host_observation(args.server, args.token_sha256) do
      {:ok, grant} ->
        Logger.info("register_host_grant server=#{args.server} generation=#{grant.rotation_generation} by=#{who}")

        {:ok,
         "#{args.server}: host grant seated (#{grant.subject}, generation #{grant.rotation_generation}). " <>
           "The host uses it once its role delivers the token as OPS_CENTER_HOST_GRANT."}

      {:error, :invalid_hash} ->
        {:error, "token_sha256 must be 64 lowercase hex characters (the hash, never the token)"}

      {:error, :unknown_server} ->
        {:error, "#{args.server} is not a registered server"}

      {:error, other} ->
        {:error, "#{args.server}: #{inspect(other)}"}
    end
  end

  defp set_project_resources(args) do
    wanted = for f <- @resource_fields, v = Map.get(args, f), not is_nil(v), into: %{}, do: {f, v}
    sidecar_arg = Map.get(args, :sidecar_path)

    with :ok <- require_some(wanted, sidecar_arg),
         {:ok, project} <- fetch_project(args.project),
         :ok <- check_resources(wanted, project),
         {:ok, wanted} <- check_sidecar(wanted, sidecar_arg, project) do
      changed = Map.reject(wanted, fn {f, v} -> Map.get(project, f) == v end)
      apply_resources(project, changed)
    end
  end

  defp require_some(wanted, nil) when map_size(wanted) == 0,
    do: {:error, "give at least one of cpu_units, memory_mb, disk_size_mb, sidecar_path"}

  defp require_some(_, _), do: :ok

  # B-18: a sidecar is a host zvol, never another device class, and never one
  # another project (or another project's placement) already attaches: two VMs
  # writing one ext4 device corrupt it.
  defp check_sidecar(wanted, nil, _project), do: {:ok, wanted}
  defp check_sidecar(wanted, "none", _project), do: {:ok, Map.put(wanted, :sidecar_path, nil)}

  defp check_sidecar(wanted, path, project) do
    cond do
      not Regex.match?(@sidecar_re, path) or String.contains?(path, "..") ->
        {:error, "sidecar_path must be a host zvol like /dev/zvol/<pool>/<name>, or \"none\" (got #{inspect(path)})"}

      holder = sidecar_holder(path, project) ->
        {:error, "sidecar_path #{path} is already attached to #{holder}; one device serves one project"}

      true ->
        {:ok, Map.put(wanted, :sidecar_path, path)}
    end
  end

  defp sidecar_holder(path, project) do
    other_project =
      Project
      |> Ash.Query.filter(sidecar_path == ^path and id != ^project.id)
      |> Ash.Query.select([:slug])
      |> Ash.read!(authorize?: false)
      |> List.first()

    other_placement =
      OpsCenter.Domain.Placement
      |> Ash.Query.filter(sidecar_path == ^path and project_id != ^project.id)
      |> Ash.Query.load(project: [:slug])
      |> Ash.read!(authorize?: false)
      # --- B-39: host grants -----------------------------------------------------
      |> List.first()

    cond do
      other_project ->
        other_project.slug

      other_placement ->
        "#{other_placement.project.slug} (placement on #{other_placement.server_name})"

      true ->
        nil
    end
  end

  defp check_resources(wanted, project) do
    Enum.find_value(@resource_fields, :ok, fn f ->
      case Map.fetch(wanted, f) do
        {:ok, v} -> resource_error(f, v, Map.get(project, f))
        :error -> nil
      end
    end)
  end

  defp resource_error(f, v, current) do
    # --- B-5130: resources ----------------------------------------------------
    range = resource_range(f)

    cond do
      v not in range ->
        {:error, "#{f} must be between #{range.first} and #{range.last} (got #{v})"}

      f == :disk_size_mb and is_integer(current) and v < current ->
        {:error, "disk_size_mb is grow-only: #{v} is below the current #{current} MB, and fusebox never shrinks an image"}

      true ->
        nil
    end
  end

  defp resource_range(:cpu_units), do: @cpu_range
  defp resource_range(:memory_mb), do: @memory_range
  defp resource_range(:disk_size_mb), do: @disk_range

  defp apply_resources(project, changed) when map_size(changed) == 0, do: {:ok, "#{project.slug}: resources unchanged"}

  defp apply_resources(project, changed) do
    project
    |> Ash.Changeset.for_update(:update, changed)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, updated} ->
        fields = @resource_fields ++ [:sidecar_path]

        summary =
          Enum.map_join(fields -- (fields -- Map.keys(changed)), ", ", fn f ->
            "#{f} #{shown(Map.get(project, f))} -> #{shown(Map.get(updated, f))}"
          end)

        Logger.info("set_project_resources #{project.slug}: #{summary}")
        {:ok, "#{project.slug}: #{summary}. The next VM start or swap uses the new values."}

      {:error, e} ->
        {:error, "resource update failed: #{Exception.message(to_ash_error(e))}"}
    end
  end

  defp rename_project(args, actor) do
    name = String.trim(Map.get(args, :name) || "")

    with {:ok, name} <- check_name(name),
         {:ok, project} <- fetch_readable_project(args.project, actor) do
      if project.name == name do
        {:ok, "#{project.slug}: name unchanged"}
      else
        audited_rename(project, name, actor)
      end
    end
  end

  defp check_name(""), do: {:error, "name must not be empty"}

  defp check_name(name) do
    max = Project.name_max_length()

    if String.length(name) > max,
      do: {:error, "name is #{String.length(name)} characters; at most #{max} are allowed"},
      else: {:ok, name}
  end

  # A project the caller cannot read reads as missing, so slugs don't leak.
  defp fetch_readable_project(slug, actor) do
    Project
    |> Ash.Query.filter(slug == ^slug)
    |> Ash.read_one(actor: actor, authorize?: true)
    |> case do
      {:ok, %Project{} = project} -> {:ok, project}
      {:ok, nil} -> {:error, "no project with slug #{inspect(slug)}"}
      {:error, %Forbidden{}} -> {:error, "no project with slug #{inspect(slug)}"}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp audited_rename(project, name, actor) do
    project
    |> Ash.Changeset.for_update(:rename, %{name: name}, actor: actor, authorize?: true)
    |> Ash.update()
    |> case do
      {:ok, updated} ->
        reason = "name #{inspect(project.name)} -> #{inspect(updated.name)}"

        row =
          OperatorAction.record!(
            :project_renamed,
            project.id,
            nil,
            nil,
            reason,
            actor && Map.get(actor, :id),
            authorize?: false
          )

        _ = OperatorAction.update_outcome(row, :ok, nil, authorize?: false)
        Logger.info("FleetControl: rename_project #{project.slug}: #{reason}")
        {:ok, "#{project.slug}: #{reason}. Nothing restarts; the config hash is unchanged."}

      {:error, %Forbidden{} = e} ->
        {:error, e}

      {:error, e} ->
        {:error, "#{project.slug}: #{describe_errors(e)}"}
    end
  end

  defp shown(nil), do: "none"
  defp shown(v), do: v

  defp repin_project(slug, version) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, intent} <- fetch_intent(project),
         {:ok, artifact} <- resolve_artifact(project, version) do
      intent
      # --- B-67: display name ----------------------------------------------------
      |> Ash.Changeset.for_update(:update, %{
        desired_version: artifact.artifact_hash,
        source_ref: artifact.source_ref,
        desired_version_set_at: DateTime.utc_now()
      })
      |> Ash.update(authorize?: false)
      |> case do
        {:ok, _updated} ->
          Logger.info("FleetControl: repinned #{slug} → #{short(artifact.artifact_hash)}")

          {:ok,
           "repinned #{slug} desired_version → #{short(artifact.artifact_hash)} (source_ref #{short(artifact.source_ref)}); reconciler will converge"}

        {:error, reason} ->
          {:error, "failed to repin #{slug}: #{inspect(reason)}"}
      end
    end
  end

  defp resolve_artifact(project, version) do
    version = String.trim(version)

    ready =
      BuildArtifact
      |> Ash.Query.filter(project_id == ^project.id and status == :ready)
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&String.starts_with?(&1.artifact_hash, version))

    case ready do
      [artifact] ->
        {:ok, artifact}

      [] ->
        {:error,
         "no ready build artifact for #{project.slug} matching version #{inspect(version)} (check active_builds / deployment_status)"}

      many ->
        {:error,
         "version #{inspect(version)} is ambiguous for #{project.slug} — matches #{length(many)} artifacts; use a longer prefix"}
    end
  end

  # --- pause / resume -------------------------------------------------------

  # B-892. The pin lives on the COMPOSITION entry, not on the Placement row.
  #
  # `Composition.expand/1` re-derives every placement from the spec and upserts
  # with `upsert_fields @override_fields`, and `override_value(spec,
  # :version_pinned)` defaults to `false`. So a pin written directly onto a
  # Placement survives only until the next expander pass silently reverts it —
  # which is the worst kind of wrong, because the operator sees the write
  # succeed and the role deploys anyway.
  #
  # Writing the spec is therefore the durable form: the expander propagates it
  # to the placement, and `Placements.resolve/2` overlays the placement's
  # `version_pinned` over the ProjectIntent's.
  defp pin_role(slug, role_name, pinned) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, composition} <- put_role_pin(project.composition || [], role_name, pinned) do
      project
      |> Ash.Changeset.for_update(:update, %{composition: composition}, authorize?: false)
      |> Ash.update()
      |> case do
        {:ok, _} ->
          # --- repin ----------------------------------------------------------------
          {:ok,
           "#{slug} role #{role_name} #{if pinned, do: "PINNED — it will not be recreated by a deploy until unpinned", else: "unpinned — it resumes tracking on the next reconcile"}"}

        {:error, reason} ->
          {:error, "failed to #{if pinned, do: "pin", else: "unpin"} #{slug}/#{role_name}: #{inspect(reason)}"}
      end
    end
  end

  # Refuse an unknown role rather than silently writing a pin nobody reads. A
  # typo'd name would otherwise return success while the role kept deploying.
  defp put_role_pin(composition, role_name, pinned) do
    names = Enum.map(composition, &entry_name/1)

    if role_name in names do
      {:ok,
       Enum.map(composition, fn entry ->
         if entry_name(entry) == role_name, do: set_pin(entry, pinned), else: entry
       end)}
    else
      {:error, "no composition entry named #{inspect(role_name)}; known: #{inspect(Enum.reject(names, &is_nil/1))}"}
    end
  end

  # Composition entries survive a JSONB round-trip, so a key may be a string or
  # an atom depending on whether the map was just built or just loaded. Same
  # trap the ProbeIdempotency flags hit in example_app.
  defp entry_name(entry), do: Map.get(entry, "name") || Map.get(entry, :name)

  defp set_pin(entry, pinned) do
    if Map.has_key?(entry, :name),
      do: Map.put(entry, :version_pinned, pinned),
      else: Map.put(entry, "version_pinned", pinned)
  end

  defp set_paused(slug, value) do
    with {:ok, project} <- fetch_project(slug) do
      action = if value, do: :pause, else: :resume

      ProjectIntent
      |> Ash.ActionInput.for_action(action, %{project_id: project.id})
      |> Ash.run_action(authorize?: false)
      |> case do
        {:ok, _} ->
          {:ok,
           "#{slug} #{if value, do: "paused", else: "resumed"} (reconciler #{if value, do: "will not act", else: "active"})"}

        {:error, reason} ->
          {:error, "failed to #{action} #{slug}: #{inspect(reason)}"}
      end
    end
  end

  # Dispatch a reconciler re-evaluation ASYNCHRONOUSLY. `Loop.reevaluate_all/0`
  # is a synchronous `GenServer.call` with a 5s timeout, and `do_reevaluate_all`
  # (every project×server pair) routinely exceeds 5s in prod → the caller exits
  # with `{:timeout, ...}`, which over MCP surfaces as a 500. We only need to
  # *nudge* the loop, so we `send/2` the same `:reevaluate_all` message its
  # periodic tick uses (handled by `Loop.handle_info/2`): fire-and-forget, no
  # timeout. Returns `{:error, :reconciler_not_running}` if no loop is registered
  # on this node (defensive — in prod every ops_center node runs one).
  #
  # B-3256: only the Oban peer leader's Loop evaluates (`Loop.actuating_node?/0`),
  # so a nudge served by a follower is sent to the LEADER's Loop; nudging the
  # local one would be a silent no-op. No resolvable leader (or this node is
  # it) → the local Loop, as before.
  defp dispatch_reevaluate do
    case OpsCenter.Monitoring.LeaderElection.leader_node() do
      leader when is_atom(leader) and leader not in [nil, node()] ->
        send({Loop, leader}, :reevaluate_all)
        :ok

      _ ->
        case Process.whereis(Loop) do
          nil ->
            {:error, :reconciler_not_running}

          pid ->
            send(pid, :reevaluate_all)
            :ok
        end
    end
  end

  @doc """
  B-1609: the recycle mechanism, callable from the fenced agent path
  (`OpsCenter.Maintenance.VmRecycle`) without re-entering the admin-gated action.

  B-1870: placement-aware. `placement` names WHICH of the project's placements
  on the server to recycle. When omitted, exactly one replica may be present —
  an ambiguous call refuses with the candidate list instead of guessing. (The
  pre-fix path stopped the DEFAULT vm name regardless, which silently no-ops
  for every named placement: fusebox resolves empty opts to `vm_name(slug,
  hash, "default")`, misses the registry AND the kernel, and B-1057's
  kernel-truth check then correctly reports that wrongly-named VM "gone" —
  `example-app-compute` on a build host survived two "successful" recycles this way
  on 2026-10-10.)
  """
  @spec recycle(String.t(), String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def recycle(slug, server_name, placement \\ nil), do: recycle_vm(slug, server_name, placement, false)

  defp recycle_vm(slug, server_name, placement, force?) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, server} <- fetch_server(server_name),
         {:ok, {placement_name, hash}} <- resolve_recycle_target(project, server, placement),
         :ok <- continuity_fence(project, server, placement_name, force?),
         {:ok, node} <- FuseboxActuator.resolve_node(server) do
      FirecrackerManager.ensure_fusebox_cookie(node)

      case :rpc.call(
             node,
             Fusebox.ControlPlane,
             :stop_vm_for_version,
             # B-1870: scope the stop to THIS placement's VM (mirrors
             # swap_reap's B-512 fix). fusebox's vm_name(_, _, "default") ==
             # vm_name(_, _, nil), so this is byte-identical for un-composed
             # projects and correct for named placements.
             [slug, hash, [placement_name: placement_name]],
             @stop_timeout
           ) do
        result when result in [:ok, {:error, :not_running}] ->
          dispatch_reevaluate()

          Logger.info(
            "FleetControl: recycled #{slug}@#{server_name}/#{placement_name} (stopped #{short(hash)}, reconciler recreating)"
          )

          {:ok,
           "recycled #{slug} on #{server_name} (placement #{placement_name}): stopped VM at #{short(hash)}, reconciler re-evaluation dispatched to recreate it at desired_version"}

        {:badrpc, reason} ->
          {:error, "fusebox node #{inspect(node)} unreachable: #{inspect(reason)}"}

        {:error, reason} ->
          {:error, "fusebox stop failed for #{slug}@#{server_name}: #{inspect(reason)}"}

        other ->
          {:error, "unexpected fusebox reply recycling #{slug}@#{server_name}: #{inspect(other)}"}
      end
    end
  end

  # B-1883: serving-continuity fence. On 2026-10-10 an MCP `recycle_vm` stopped
  # other_app's only VM on a compute host — healthy, serving, held at the old
  # version by the rolling gate while a compute host swapped. a compute host's swap then held
  # at :await_peer_serving (B-359: no peer UP) while a compute host held at
  # :await_rolling_peer (earlier server not converged): a circular wait that ran
  # production on one VM until it was broken by hand. The fenced agent path
  # (VmRecycle, B-1609) already refuses this; the operator path did not.
  #
  # Only a HEALTHY target is fenced — recycling a stale / crash-looping / down VM
  # is this action's documented purpose and stays unconditional.
  @doc false
  def continuity_fence(project, server, placement_name, force?, now \\ DateTime.utc_now())

  def continuity_fence(_project, _server, _placement_name, true, _now), do: :ok

  # --- recycle --------------------------------------------------------------
  def continuity_fence(project, server, placement_name, false, now) do
    replicas = placement_replicas(project, placement_name)
    {here, elsewhere} = Enum.split_with(replicas, &(&1.server_id == server.id))

    cond do
      not Enum.any?(here, &serving?(&1, now)) ->
        :ok

      (swaps = open_swaps(project)) != [] ->
        {:error,
         "refusing to recycle #{project.slug}@#{server.name}/#{placement_name}: the VM is healthy and " <>
           "a swap is in flight (#{describe_swaps(swaps)}). Stopping a serving replica mid-rollout can " <>
           "strand the project — the rolling and HAProxy-swing gates wait on each other (B-1883). Let " <>
           "the rollout finish, or pass force: true as a deliberate decision."}

      elsewhere != [] and not Enum.any?(elsewhere, &serving?(&1, now)) ->
        {:error,
         "refusing to recycle #{project.slug}@#{server.name}/#{placement_name}: it is the only healthy " <>
           "replica — no other server is serving this placement, so the recycle takes #{project.slug} " <>
           "fully down (B-1883). Pass force: true as a deliberate decision."}

      true ->
        :ok
    end
  end

  defp placement_replicas(project, placement_name) do
    ReplicaState
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&((&1.placement_name || "default") == placement_name))
  end

  defp serving?(%{health: :ok, last_heartbeat_at: %DateTime{} = at}, now),
    do: DateTime.diff(now, at) <= @serving_fresh_seconds

  defp serving?(_replica, _now), do: false

  defp open_swaps(project) do
    SwapAttempt
    |> Ash.Query.filter(project_id == ^project.id and is_nil(ended_at))
    |> Ash.Query.load(:server)
    |> Ash.read!(authorize?: false)
  end

  defp describe_swaps(swaps) do
    Enum.map_join(swaps, ", ", fn swap ->
      server = (swap.server && swap.server.name) || "?"
      "#{server} #{swap.phase} -> #{short(swap.target_version)}"
    end)
  end

  # B-1870: WHICH (placement, hash) does a recycle target? Every ReplicaState
  # row with an observed_version for (project, server) is a candidate. A nil
  # `placement` resolves only when the candidate set is unambiguous — the old
  # LIMIT 1 over this same set picked an arbitrary row and then dropped the
  # placement on the floor anyway.
  defp resolve_recycle_target(project, server, nil) do
    case observed_vms(project, server) do
      [] ->
        {:error, no_vm_message(project, server)}

      [{placement_name, hash}] ->
        {:ok, {placement_name, hash}}

      candidates ->
        {:error, ambiguous_message(project, server, candidates)}
    end
  end

  defp resolve_recycle_target(project, server, placement) do
    candidates = observed_vms(project, server)

    case List.keyfind(candidates, placement, 0) do
      {^placement, hash} ->
        {:ok, {placement, hash}}

      nil ->
        suffix = if candidates == [], do: "", else: " (have: #{placement_names(candidates)})"

        {:error, "no placement #{inspect(placement)} of #{project.slug} on #{server.name} with a running VM#{suffix}"}
    end
  end

  defp observed_vms(project, server) do
    ReplicaState
    |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and not is_nil(observed_version))
    |> Ash.read!(authorize?: false)
    |> Enum.map(&{&1.placement_name || "default", &1.observed_version})
  end

  defp no_vm_message(project, server) do
    "no running VM recorded for #{project.slug} on #{server.name} (nothing to recycle — check list_vms)"
  end

  defp ambiguous_message(project, server, candidates) do
    "#{project.slug} has several placements on #{server.name} with running VMs " <>
      "(#{placement_names(candidates)}) — pass `placement` to pick one"
  end

  defp placement_names(candidates) do
    candidates |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.join(", ")
  end

  defp setup_github(args) do
    with {:ok, project} <- fetch_project(args.project) do
      # B-5295: no explicit choice leaves it to setup/2 (app webhook or not)
      opts =
        then(
          [
            rotate_key: Map.get(args, :rotate_key, false),
            prune_previous: Map.get(args, :prune_previous, false)
          ],
          &if(is_nil(Map.get(args, :webhook)), do: &1, else: &1 ++ [webhook: args.webhook])
        )

      case OpsCenter.Infrastructure.GitHubProvisioner.setup(project, opts) do
        {:ok, result} ->
          {:ok, github_setup_summary(project.slug, result)}

        {:error, :rotate_and_prune} ->
          {:error,
           "rotate_key and prune_previous together would remove the key the build agent still uses: rotate, build once, then prune_previous"}

        {:error, :github_not_connected} ->
          {:error, "GitHub is not connected: connect an account under Settings → GitHub first"}

        {:error, :github_token_rejected} ->
          {:error, "GitHub refuses OpsCenter's GitHub credential: reconnect it under Settings → GitHub"}

        {:error, {:not_github, repo}} ->
          {:error, "#{project.slug}: repo #{repo} is not on github.com"}

        {:error, {step, reason}} ->
          {:error, "#{project.slug}: GitHub #{step} failed: #{inspect(reason)}"}
      end
    end
  end

  defp github_setup_summary(slug, r) do
    lines =
      [
        "#{slug}: GitHub setup done.",
        "deploy key: #{verb_id(r.deploy_key)}",
        "webhook: #{verb_id(r.webhook)}",
        r.previous_keys != [] &&
          "previous OpsCenter keys kept (prune_previous once a build used the new key): #{Enum.join(r.previous_keys, ", ")}",
        r.removed_keys != [] && "removed OpsCenter keys: #{Enum.join(r.removed_keys, ", ")}",
        r.duplicate_hooks != [] &&
          "other hooks to OpsCenter on the repo (old secrets, their deliveries fail; prune_previous removes them): #{Enum.join(r.duplicate_hooks, ", ")}",
        r.removed_hooks != [] && "removed duplicate hooks: #{Enum.join(r.removed_hooks, ", ")}",
        r.other_keys != [] &&
          "other deploy keys on the repo (not touched): " <>
            Enum.map_join(r.other_keys, ", ", &"#{&1.title} (#{&1.id})"),
        binding_line(r.binding)
      ]

    lines |> Enum.filter(&is_binary/1) |> Enum.join("\n")
  end

  defp verb_id({verb, id}), do: "#{verb} (#{id})"
  defp verb_id(:skipped), do: "skipped"
  defp verb_id(:app), do: "delivered by the GitHub App (no per-repo hook)"

  defp binding_line(:ok), do: nil

  # --- lookups --------------------------------------------------------------

  # --- B-24: GitHub setup ---------------------------------------------------
  defp binding_line(:activated), do: "build agent's deploy-key binding was staged (inactive); it is active now"

  defp binding_line({:elsewhere, service, key}),
    do: "note: the build agent's deploy-key binding points at #{service}/#{key}, not the key set up here"

  defp binding_line({:error, reason}), do: "warning: build agent binding failed: #{inspect(reason)}"

  defp fetch_project(slug) do
    Project
    |> Ash.Query.filter(slug == ^slug)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, "no project with slug #{inspect(slug)}"}
      {:ok, project} -> {:ok, project}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp fetch_intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, "no ProjectIntent row for #{project.slug}"}
      {:ok, intent} -> {:ok, intent}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp fetch_server(name) do
    Server
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, "no server named #{inspect(name)}"}
      {:ok, server} -> {:ok, server}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp short(nil), do: "?"
  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)

  defp regen_env(nil) do
    projects = Ash.read!(Project, authorize?: false)
    Enum.each(projects, &SyncIntent.sync_for_project(&1.id))

    {:ok, "Recomputed desired_config_hash for #{length(projects)} project(s); the reconciler converges any that changed."}
  end

  defp regen_env(slug) do
    with {:ok, project} <- fetch_project(slug) do
      before = current_config_hash(project)
      SyncIntent.sync_for_project(project.id)
      after_hash = current_config_hash(reload(project))

      tail =
        if before == after_hash,
          do: " (unchanged)",
          else: " (changed → reconciler will apply_config)"

      {:ok, "regen #{slug}: config hash #{short(before)} → #{short(after_hash)}#{tail}"}
    end
  end

  defp current_config_hash(project) do
    case fetch_intent(project) do
      {:ok, intent} -> intent.desired_config_hash
      _ -> nil
    end
  end

  defp reload(project), do: Ash.get!(Project, project.id, authorize?: false)

  defp set_config_key(slug, key, value) do
    case secret_shaped(key, value) do
      false ->
        with {:ok, project} <- fetch_project(slug) do
          config = Map.put(project.config || %{}, key, value)
          update_project_config(project, config, "set #{key}")
        end

      {kind, detail} ->
        {:error,
         "Refused: #{key} looks like a SECRET (#{kind}: #{detail}). Security never lives in a plaintext env var. " <>
           "Use set_secret(project: \"#{slug}\", env_key: \"#{key}\", secret_service: …, secret_key: …) to stage a binding " <>
           "and set the value in the ops-center UI — the value never passes through this channel."}
    end
  end

  defp delete_config_key(slug, key) do
    with {:ok, project} <- fetch_project(slug) do
      config = Map.delete(project.config || %{}, key)
      update_project_config(project, config, "delete #{key}")
    end

    # === B-389: env / config / secret-binding helpers =========================
  end

  defp update_project_config(project, config, label) do
    project
    |> Ash.Changeset.for_update(:update, %{config: config})
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _} ->
        {:ok, "#{project.slug}: config #{label}; config-hash recompute fired (SyncIntentAfterProject)."}

      {:error, e} ->
        {:error, "config update failed: #{Exception.message(to_ash_error(e))}"}
    end
  end

  # B-389: refuse a secret-shaped value; the rule lives in SecretShape so the
  # renderers (get_env, Project.mcp_config) redact with the same one (B-2018).
  defp secret_shaped(key, value), do: SecretShape.secret_shaped(key, value)

  # --- Tier 2: secret bindings (mapping only, never a value) ---

  # B-20: an existing binding for (project, env var) is updated in place, so
  # set_binding activates what set_secret staged (and re-points a live one)
  # in one write and one config-hash recompute. Creating it again hit the
  # unique_project_env_var identity and surfaced as an internal error.
  defp set_binding(slug, env_key, service, key, via, active?) do
    with {:ok, _project} <- fetch_project(slug) do
      existing = find_binding(slug, env_key)
      # Omitted via: a new binding defaults to bundle; an existing one keeps
      # its delivery, so re-pointing it never moves it on or off disk.
      via_atom =
        if via in [nil, ""], do: (existing && existing.via) || :bundle, else: parse_via(via)

      # --- Tier 3: plaintext config (with the secret-shaped guard) ---
      via = Atom.to_string(via_atom)

      attrs = %{
        secret_service: service,
        secret_key: key,
        via: via_atom,
        is_active: active?
      }

      {result, verb} =
        case existing do
          nil ->
            {ContainerBinding
             |> Ash.Changeset.for_create(
               :create,
               Map.merge(attrs, %{project_slug: slug, env_var_name: env_key})
             )
             |> Ash.create(authorize?: false), "bound"}

          existing ->
            verb = if existing.is_active, do: "updated", else: "activated"

            {existing
             |> Ash.Changeset.for_update(:update, attrs)
             |> Ash.update(authorize?: false), verb}
        end

      # --- regen_env ---

      case result do
        {:ok, _} ->
          staged = if active?, do: "", else: ", staged inactive"

          pending =
            if secret_value_fingerprint(service, key) == nil,
              do: " Note: the secret value is not set yet (Settings → Secrets).",
              else: ""

          {:ok,
           "#{slug}: #{verb} #{env_key} → #{service}/#{key} (via #{via}#{staged}); config-hash recompute fired.#{pending}"}

        {:error, e} ->
          {:error, "binding #{verb} failed for #{env_key} on #{slug}: #{binding_error(e)}"}
      end
    end
  end

  # A refusal names the field and reason, never Ash breadcrumbs or a trace.
  defp binding_error(e) do
    case to_ash_error(e) do
      %{errors: [_ | _] = errors} ->
        Enum.map_join(errors, "; ", fn err ->
          field = Map.get(err, :field)
          msg = Map.get(err, :message) || Exception.message(err)
          if field, do: "#{field}: #{msg}", else: msg
        end)

      other ->
        Exception.message(other)
    end
  end

  defp remove_binding(slug, env_key) do
    case find_binding(slug, env_key) do
      nil ->
        {:error, "no binding for #{env_key} on #{slug}"}

      binding ->
        binding |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy!(authorize?: false)

        {:ok, "#{slug}: removed binding #{env_key} (secret value untouched); config-hash recompute fired."}
    end
  end

  defp stage_secret(slug, env_key, service, key, via, purpose) do
    with {:ok, _project} <- fetch_project(slug) do
      value_set? = secret_value_fingerprint(service, key) != nil
      _ = maybe_stage_binding(slug, env_key, service, key, via, purpose)
      {:ok, secret_guidance(slug, env_key, service, key, via, value_set?)}
    end
  end

  defp maybe_stage_binding(slug, env_key, service, key, via, purpose) do
    case find_binding(slug, env_key) do
      nil ->
        ContainerBinding
        |> Ash.Changeset.for_create(:create, %{
          project_slug: slug,
          env_var_name: env_key,
          secret_service: service,
          secret_key: key,
          via: parse_via(via),
          is_active: false,
          description: purpose || "staged via set_secret (B-389) — value pending"
        })
        |> Ash.create(authorize?: false)

      _existing ->
        :exists
    end
  end

  defp secret_guidance(slug, env_key, service, key, via, value_set?) do
    note =
      if value_set?,
        do: " — NOTE: a value already exists for #{service}/#{key}; you may only need to activate the binding.",
        else: "."

    String.trim("""
    🔐 Secrets are never set over MCP — this tool has no value parameter.
    Staged binding: #{env_key} → #{service}/#{key} (via #{via}) as INACTIVE (no deploy, no boot impact).

    To set the value (human, in the ops-center UI):
      1. Settings → Secrets → add service "#{service}", key "#{key}", paste the value#{note}
      2. Activate it: set_binding(project: "#{slug}", env_key: "#{env_key}", secret_service: "#{service}", secret_key: "#{key}", via: "#{via}") (same arguments; it activates the staged binding).
      3. Run regen_env("#{slug}") to converge.

    The value never passes through this agent or the MCP channel.
    """)
  end

  defp get_env(slug, _server) do
    with {:ok, project} <- fetch_project(slug) do
      # B-2018: Tier 3 is plaintext by contract, but a secret misfiled there
      # before the set_config_key guard must still never reach a transcript.
      config = SecretShape.redact_config(project.config)
      bindings = list_bindings(slug)

      # --- set_secret: stage the wiring + return UI guidance (NO value ever) ---

      config_lines =
        config
        |> Enum.sort_by(fn {k, _} -> k end)
        |> Enum.map(fn {k, v} -> "  #{k}=#{v}" end)

      binding_lines =
        Enum.map(bindings, fn b ->
          state = if b.is_active, do: "active", else: "STAGED (inactive / value pending)"

          "  #{b.env_var_name} → #{b.secret_service}/#{b.secret_key} [via #{b.via}, #{state}, fp #{binding_fingerprint(b)}]"
        end)

      {:ok,
       String.trim("""
       env surface for #{slug}:#{environment_line(project)}

       Tier 3 — plaintext config (#{map_size(config)}):
       #{render_lines(config_lines)}

       Tier 2 — secret bindings (#{length(bindings)}, values fingerprinted, never decrypted):
       #{render_lines(binding_lines)}
       """)}
    end
  end

  # B-57: the derived framework environment variable and where it comes from.
  defp environment_line(%{stack: stack} = project) when stack in [:laravel, :php_plain] do
    case EnvBuilder.app_env_source(project) do
      {value, :test_custom} -> "\nAPP_ENV=#{value} (environment test, custom name)"
      {value, :test_default} -> "\nAPP_ENV=#{value} (environment test, default)"
      {value, :default} -> "\nAPP_ENV=#{value} (default)"
    end
  end

  defp environment_line(%{stack: :nextjs}), do: "\nNODE_ENV=production (every environment)"
  defp environment_line(_project), do: ""

  defp render_lines([]), do: "  (none)"
  defp render_lines(lines), do: Enum.join(lines, "\n")

  defp binding_fingerprint(b) do
    case secret_value_fingerprint(b.secret_service, b.secret_key) do
      nil -> "VALUE NOT SET"
      fp -> fp
    end

    # --- get_env: render the effective surface (secrets fingerprinted) ---
  end

  defp parse_via("env_file"), do: :env_file
  defp parse_via(_), do: :bundle

  defp find_binding(slug, env_key) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^slug and env_var_name == ^env_key)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp list_bindings(slug) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^slug)
    |> Ash.Query.sort(:env_var_name)
    |> Ash.read!(authorize?: false)
  end

  # Mirror ConfigHash: a secret's content fingerprint is id + updated_at (never
  # the value). nil when no Secret row exists yet (value not set).
  defp secret_value_fingerprint(service, key) do
    case Secret.get_by_service_and_key(service, key, authorize?: false, not_found_error?: false) do
      {:ok, %{id: id, updated_at: ts}} -> "#{short(id)}@#{ts && DateTime.to_iso8601(ts)}"
      _ -> nil
    end
  end

  @stacks ~w(phoenix otp laravel php_plain nextjs flask static)

  defp add_project(args) do
    with :ok <- check_stack(args.stack),
         :ok <- check_servers(args.target_servers),
         {:ok, environment} <- check_environment(args[:environment]) do
      # Required by Project; a project with no public site gets an
      # internal name, as the platform projects do.
      attrs =
        Map.reject(
          %{
            slug: args.slug,
            name: args.name,
            repo: args.repo,
            branch: args.branch,
            stack: String.to_existing_atom(args.stack),
            target_servers: args.target_servers,
            port: args.port,
            database_name: args.slug,
            memory_mb: args[:memory_mb],
            cpu_units: args[:cpu_units],
            domain: args[:domain] || "#{String.replace(args.slug, "_", "-")}.internal",
            environment: environment,
            app_environment_name: args[:app_environment_name]
          },
          # --- shared ---
          fn {_k, v} -> is_nil(v) end
        )

      case Project.create(attrs, authorize?: false) do
        {:ok, project} ->
          Logger.info("FleetControl: added project #{project.slug} (#{project.repo} @ #{project.branch})")

          env = if project.environment, do: " as the #{project.environment} environment", else: ""

          {:ok,
           "added project #{project.slug}#{env} (#{project.repo} @ #{project.branch}) on #{Enum.join(project.target_servers, ", ")}; next: provision_project inside a break-glass window, then build_project"}

        {:error, error} ->
          {:error, "could not add project #{inspect(args.slug)}: #{describe_errors(error)}"}
      end
    end
  end

  defp check_environment(nil), do: {:ok, nil}
  defp check_environment("test"), do: {:ok, :test}
  defp check_environment("live"), do: {:ok, :live}

  # --- B-5108: add / provision / build a tenant project ---------------------
  defp check_environment(other), do: {:error, "unknown environment #{inspect(other)}; one of: test, live"}

  defp link_environments(%{test: test, live: live}) do
    case Environments.link(test, live) do
      {:ok, %{test: t, live: l}} ->
        {:ok,
         "linked #{t.slug} (test) and #{l.slug} (live): one mission page; #{l.slug} runs #{t.slug}'s builds with its version pinned (repin_project to move it)"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp refresh_test_from_live(%{project: slug}, actor) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, proposal} <- OpsCenter.Environments.Refresh.request(project, actor) do
      {:ok,
       "filed for approval on /approvals (proposal #{proposal.id}): #{proposal.proposed_action} Test's data changes only once a person approves it."}
    end
  end

  defp promote_to_live(%{project: slug} = args, actor) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, proposal} <- OpsCenter.Environments.Promote.request(project, args[:version], actor) do
      {:ok,
       "filed for approval on /approvals (proposal #{proposal.id}): #{proposal.proposed_action} Live changes only once a person approves it."}
    end
  end

  # B-57: environment (and test APP_ENV name) of an existing project.
  defp set_project_environment(args, actor) do
    with {:ok, environment} <- check_environment(args[:environment]),
         {:ok, project} <- fetch_project(args.project) do
      name = args[:name]
      clears? = environment != :test and is_binary(project.app_environment_name)
      reason = "environment #{environment || "none"}" <> if(name, do: " name #{name}", else: "")

      audited_env(project, reason, actor, fn ->
        if name != nil and environment != :test do
          {:error, "name is only allowed with environment \"test\" (live and unset projects run as production)"}
        else
          attrs = %{
            environment: environment,
            app_environment_name: if(environment == :test, do: name)
          }

          project
          |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
          |> Ash.update()
          # --- B-5260: test/live environments ----------------------------------------
          |> case do
            {:ok, p} ->
              # B-26: the edge's noindex follows the stage at once, not at the next tick.
              Task.start(fn -> OpsCenter.Infrastructure.HAProxyConfigSync.sync_domain_maps() end)
              {:ok, environment_message(p, clears?)}

            {:error, e} ->
              {:error, "#{project.slug}: #{describe_errors(e)}" <> unlink_hint(project, e)}
          end
        end
      end)
    end
  end

  defp environment_message(p, clears?) do
    env =
      if p.environment,
        do: "the #{p.environment} environment",
        else: "not part of a test/live pair"

    app_env =
      if p.stack in [:laravel, :php_plain], do: "; APP_ENV=#{EnvBuilder.app_env(p)}", else: ""

    cleared = if clears?, do: "; the test APP_ENV name was cleared", else: ""

    "#{p.slug} is now #{env}#{app_env}#{cleared}; the config change rolls out through the normal apply (config hash recomputed)"
  end

  # A linked live project fails on environment_of; name the way out.
  defp unlink_hint(%{environment: :live, environment_of: of}, _error) when is_binary(of),
    do: " (it is linked to its test project #{of}; unlink_environments first)"

  defp unlink_hint(_project, _error), do: ""

  defp audited_env(project, reason, actor, fun) do
    row =
      OperatorAction.record!(
        :project_environment_set,
        project.id,
        nil,
        nil,
        reason,
        actor && Map.get(actor, :id),
        authorize?: false
      )

    result = fun.()

    {outcome, detail} =
      case result do
        {:ok, msg} -> {:ok, msg}
        {:error, msg} -> {:error, to_string(msg)}
      end

    _ =
      OperatorAction.update_outcome(row, outcome, String.slice(detail, 0, 500), authorize?: false)

    Logger.info("FleetControl: set_project_environment #{project.slug}: #{reason} → #{outcome}")
    result
  end

  defp unlink_environments(%{live: live}) do
    case Environments.unlink(live) do
      {:ok, %{live: l}} ->
        {:ok,
         "unlinked #{l.slug} from its test project; it keeps environment live and its version pin, and no longer runs the test project's builds"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp describe_errors(%{errors: [_ | _] = errors}) do
    Enum.map_join(errors, "; ", fn
      %{field: field, message: message} when not is_nil(field) -> "#{field} #{message}"
      error -> error |> Exception.message() |> String.split("\n") |> hd()
    end)
  end

  defp describe_errors(error), do: inspect(error)

  defp check_stack(stack) when stack in @stacks, do: :ok

  defp check_stack(stack), do: {:error, "unknown stack #{inspect(stack)}; one of: #{Enum.join(@stacks, ", ")}"}

  defp check_servers([]), do: {:error, "target_servers must name at least one registered server"}

  defp check_servers(names) do
    known = Server |> Ash.read!(authorize?: false) |> MapSet.new(& &1.name)

    case Enum.reject(names, &MapSet.member?(known, &1)) do
      [] -> :ok
      unknown -> {:error, "unknown server(s): #{Enum.join(unknown, ", ")}"}
    end
  end

  defp provision_project(args, actor) do
    extensions = args[:pg_extensions] || []

    with {:ok, project} <- fetch_project(args.project),
         :ok <- SshProvisioner.check_extensions(extensions) do
      if ProvisioningGate.active?() do
        with :ok <- provision_precheck(project, extensions) do
          enqueue_provisioning(project, extensions, actor)
        end
      else
        ProvisioningGate.refuse!("mcp_provision_project",
          project: project.slug,
          user_id: actor && actor.id,
          reason: "no_break_glass_window"
        )

        {:error,
         "provisioning is closed: open a break-glass window (PROVISIONING_BREAK_GLASS_UNTIL) on the control plane first"}
      end
    end
  end

  # B-1: on an installation that declares its databases in Ansible, refuse
  # before anything is generated or queued, and keep the reason on the
  # project so it can be read later.
  defp provision_precheck(project, extensions) do
    with :ansible <- AnsibleDatabases.mode(),
         {:error, instructions} <- ProvisionWorker.ansible_check(project, extensions) do
      _ =
        Ash.update(project, %{provisioning_error: instructions},
          action: :update,
          authorize?: false
        )

      {:error, instructions}
    else
      _ -> :ok
    end
  end

  defp enqueue_provisioning(project, extensions, actor) do
    %{"project_id" => project.id, "pg_extensions" => extensions}
    |> ProvisionWorker.new()
    |> Oban.insert()
    |> case do
      {:ok, job} ->
        Logger.info("FleetControl: provisioning #{project.slug} (job #{job.id}) by #{actor && actor.email}")

        {:ok,
         "provisioning #{project.slug} (job #{job.id}); watch deployment_status. GitHub is skipped when it is not connected"}

      {:error, reason} ->
        {:error, "could not enqueue provisioning for #{project.slug}: #{inspect(reason)}"}
    end
  end

  defp build_project(args) do
    with {:ok, project} <- fetch_project(args.project),
         :ok <- check_sha(args.sha) do
      case BuildIntake.record_push(project, args.sha, args.ref) do
        :ok ->
          Logger.info("FleetControl: build queued for #{project.slug} at #{short(args.sha)} (#{args.ref})")

          {:ok, "build queued for #{project.slug} at #{short(args.sha)} (#{args.ref}); watch active_builds"}

        :error ->
          {:error, "could not queue a build for #{project.slug}; see the control plane log"}
      end
    end
  end

  defp check_sha(sha) do
    if sha =~ ~r/\A[0-9a-f]{40}\z/,
      do: :ok,
      else: {:error, "sha must be a full 40-character lowercase commit sha, got #{inspect(sha)}"}
  end

  defp to_ash_error(%{__exception__: true} = e), do: e
  defp to_ash_error(e), do: Ash.Error.to_error_class(e)
end

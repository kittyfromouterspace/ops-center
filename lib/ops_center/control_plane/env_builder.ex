defmodule OpsCenter.ControlPlane.EnvBuilder do
  @moduledoc """
  Build the canonical env file content for a project on a given server.

  Replaces the env-content-building logic from the deleted
  `OpsCenter.Infrastructure.SshProvisioner.build_env_content/2`. The
  *delivery* mechanism is now `OpsCenter.ControlPlane.EnvWriter` which
  RPCs `Fusebox.Env.write/2`, but the content shape is unchanged so
  releases that worked under the legacy pipeline still work.

  The output is a single string of `KEY=VALUE` lines, terminated with a
  newline. Order is stable so the same inputs always produce the same
  bytes (this matters for the config-hash invariants discussed in
  `docs/future-architecture.md`).

  Inputs:

    * `project` — `OpsCenter.Domain.Project` row.
    * `server_name` — one of `"server4"`, `"server5"`, etc.; selects
      per-server values like the cluster IP and PgBouncer host.
  """

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.ControlPlane.RoleEnv
  alias OpsCenter.Domain.ContainerSecretResolver
  alias OpsCenter.Domain.NetworkPool
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Topology

  require Ash.Query
  require Logger

  @pgbouncer_port 6432
  # B-596: read-replica endpoint port. The host's `pg_replica_proxy` HAProxy
  # (Patroni /replica-following) binds this on the fc-bridge gateway; app_a's
  # REPLICA_DATABASE_URL targets it to offload lag-tolerant reads off the leader.
  @replica_port 6433
  # Public OpsCenter URL used by every VM for callbacks (secrets
  # bootstrap, build-queue claim, build-agent → OpsCenter heartbeat,
  # in-VM HeartbeatSender). The pre-migration design pointed at a
  # static fc-bridge VM IP (172.20.N.12); post-2026-05-19 OpsCenter
  # uses hash-derived pool IPs that shift on every deploy, so a static
  # IP is wrong by tomorrow. HAProxy is the only address that survives
  # the swap cycle. The same URL is written to OPS_CENTER_URL,
  # VM_CALLBACK_URL, and BUILD_AGENT_CALLBACK_URL.
  # B-4729 scrub: the public URL is per-install config
  # (`OpsCenter.Site.public_url/0`, config :ops_center, :public_url) — no
  # deployment's real domain is baked into the code.

  @core_keys ~w(
    PHX_SERVER PORT PHX_HOST SERVER_NAME SYSLOG_HOST DATABASE_URL REPLICA_DATABASE_URL DB_PASSWORD
    DB_CONNECTION DB_HOST DB_PORT DB_DATABASE DB_USERNAME DB_SERVER DB_NAME
    REDIS_HOST REDIS_PORT REDIS_USERNAME
    VICTORIALOGS_URL VICTORIALOGS_REMOTE_ENDPOINTS CHECK_ORIGIN
    RELEASE_DISTRIBUTION RELEASE_COOKIE CLUSTER_IP RELEASE_NODE CLUSTER_NODES
    RELEASE_NODE_PREFIX CLUSTER_ADDR_PREFIX
    HEARTBEAT_ENDPOINT HEARTBEAT_PROJECT_SLUG HEARTBEAT_TOKEN
    OPS_CENTER_ENVIRONMENT OPS_CENTER_ENV_PAIR
  )

  # Log-federation baseline: the LIVE fleet (B-278 finding #5, 2026-06-19).
  # `maybe_put_remote_vlogs/2` emits VICTORIALOGS_REMOTE_ENDPOINTS for the
  # servers a project does NOT target, so a VM can read its peers' logs.
  # This was a deliberately-STATIC `["server1","server2"]` during the B-171
  # cutover (avoid config-hash churn while placing VMs on server4/5) — but B-168
  # decommissioned server1/2 (2026-06-17), so the static list pointed every VM's
  # remote log shipping at DEAD hosts → cross-host log federation broken
  # fleet-wide (and a build VM's logs unreadable — B-278 #1 diagnosis blocker).
  # Now derived from the live fleet via `FirecrackerManager.configured_servers/0`.
  # NOTE: this changes the emitted endpoints, so each project's
  # desired_config_hash moves on its NEXT recompute (mutation / redeploy) — a
  # gradual per-project apply_config, not an immediate fleet restart.
  defp configured_servers, do: FirecrackerManager.configured_servers()

  @doc """
  Build env content for a project on a given server. Returns a binary.

  ## Options

    * `:artifact_hash` — sha256 of the artifact this VM is being booted
      from. Written as `ARTIFACT_HASH=<hex>`. The in-release
      `HeartbeatSender` reads this env var and reports it as the
      `observed_version` so the reconciler can compare to
      `intent.desired_version` and reach `:converged` (per
      docs/future-architecture.md §2.3 + §5).
    * `:config_hash` — sha256 of the env+secrets snapshot the deploy
      was made for. Written as `CONFIG_HASH=<hex>`. Same pattern —
      reported as `observed_config_hash`.
  """
  @spec build(map(), String.t(), keyword()) :: binary()
  def build(%{} = project, server_name, opts \\ []) when is_binary(server_name) do
    project
    |> build_map(server_name, opts)
    |> Enum.sort()
    |> Enum.map_join("\n", fn
      {k, v} ->
        validate_env_pair!(project.slug, k, v)
        "#{k}=#{shell_quote(v)}"
    end)
    |> Kernel.<>("\n")
  end

  @doc """
  B-1613 companion: run the per-pair deployment guard (B-1456) over an env map
  ALREADY built by `build_map/2`, exactly as `build/3` would at render time.

  `build/3` re-resolves every secret binding; callers that need the MAP itself
  (the EnvBuildFailing monitoring rule inspects the resolved env) would
  otherwise pay the full resolution twice — and inside a per-rule evaluation
  budget that double resolution is enough to blow the budget and kill the
  rule (EnvBuildFailing rule_evaluate_timeout, 2026-11-20). Raises the same
  errors as the render path.
  """
  @spec validate_built_env!(String.t(), %{}) :: :ok
  def validate_built_env!(slug, built) when is_map(built) and is_binary(slug) do
    built
    |> Enum.sort()
    |> Enum.each(fn {k, v} -> validate_env_pair!(slug, k, v) end)

    :ok
  end

  @env_key_regex ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  # B-1456: a policy violation is a DEPLOYMENT failure — invalid env-var
  # names and NUL bytes cannot be represented in a sourced env file.
  defp validate_env_pair!(slug, k, v) when is_binary(k) and is_binary(v) do
    if !Regex.match?(@env_key_regex, k) do
      raise ArgumentError,
            "EnvBuilder: refusing to render invalid env key #{inspect(k)} for #{slug} (B-1456)"
    end

    if String.contains?(v, "\0") do
      raise ArgumentError, "EnvBuilder: NUL byte in value for #{k} (#{slug}) (B-1456)"
    end

    :ok
  end

  defp validate_env_pair!(slug, k, v) do
    raise ArgumentError,
          "EnvBuilder: non-binary env pair for #{slug}: #{inspect(k)} => #{inspect(v)} (B-1456)"
  end

  # B-1456 (SEC-04): literal shell quoting, every value, always. Single
  # quotes preserve every byte except the single quote itself, which is
  # escaped as '\'' — values round-trip byte-for-byte through
  # `set -a; . /etc/app.env`. The old double-quote codec escaped only `"`, so
  # $(...) and backticks EXECUTED when the guest sourced the file, and the
  # trigger class omitted ; & | ( ) — those values were emitted bare.
  defp shell_quote(value) when is_binary(value) do
    "'" <> String.replace(value, "'", ~S('\'')) <> "'"
  end

  defp shell_quote(value), do: to_string(value)

  @doc """
  Build the canonical env *map* for a project on a given server. Returns
  `%{"KEY" => "VALUE"}` with strings on both sides. Same surface as
  `build/3` minus the textual layout (no comments, no ordering).

  This is the data shape stored in the `VmBootToken.sealed_bundle`
  snapshot. The in-VM ops_center_runtime bootstrap loads it into `System` /
  `Application` env so existing `runtime.exs` paths work unchanged.
  """
  @spec build_map(map(), String.t(), keyword()) :: %{optional(String.t()) => String.t()}
  def build_map(%{} = project, server_name, opts \\ []) when is_binary(server_name) do
    {env_file_bindings, bundle_bindings} = ContainerSecretResolver.resolve_split(project.slug)
    env_file_bindings = issuer_bindings(project, env_file_bindings, bundle_bindings)

    pb_ip = pgbouncer_ip(server_name)

    # B-1455 (SEC-03/PROD-06): the delivery class is decided HERE and the
    # split is never collapsed. The disk/env-file map derives URLs from the
    # ENV-FILE DB_PASSWORD only; a :bundle DB_PASSWORD (never on disk) feeds
    # the derived URLs into bundle_secrets_map/3 (the sealed bootstrap), which
    # the guest applies in-memory. The old `|| bundle` fallback moved the
    # binding key off disk while the password-bearing URL was still written
    # to /etc/firecracker/<slug>.env on four of eight projects.
    db_password = Map.get(env_file_bindings, "DB_PASSWORD")

    core = profile_core(project, server_name, pb_ip)

    # project.config is a low-precedence base of operator-set, non-secret env
    # (e.g. build_agent's toolchain versions, ASDF/HEX/MIX paths,
    # HOST_DAEMON_URL, FUSEBOX_DEFAULT_NODE). Everything computed below —
    # core infra, bindings, cluster identity, server-aware platform URLs —
    # overrides it, so config can never shadow a derived value. Folded into
    # `desired_config_hash` via ConfigHash (separate from platform_env_map).
    project
    |> config_map()
    # B-402/B-409: per-placement role/caps/config overlay + PLACEMENT_NAME, OVER
    # project.config and UNDER the derived `core`. Keyed on the placement_name the
    # actuator threads (default "default"); byte-identical for unplaced projects.
    |> Map.merge(Placements.env_overlay(project, server_name, Keyword.get(opts, :placement_name, "default")))
    |> Map.merge(core)
    |> maybe_put_remote_vlogs(project)
    |> maybe_put_check_origin(project)
    |> maybe_put_database_url(project, db_password, pb_ip)
    |> maybe_put_replica_database_url(project, db_password, pb_ip)
    |> Map.merge(extras_map(env_file_bindings))
    |> Map.merge(heart_map(project))
    |> Map.merge(profile_cluster(project, server_name, opts))
    |> Map.merge(observation_map(opts))
    |> Map.merge(fusebox_map(project))
    |> Map.merge(heartbeat_map(project, server_name, Keyword.get(opts, :placement_name, "default")))
    |> keep_bound_internal_token(env_file_bindings)
    |> Map.merge(domains_map(project))
    |> Map.merge(step_timings_map(project))
    |> Map.merge(ssh_cert_map(project))
    |> Map.merge(github_token_map(project))
    |> Map.merge(dev_secrets_map(project))
    |> Map.merge(build_worker_map(project))
    |> Map.merge(meilisearch_map(project, pb_ip))
    # Server-aware platform URLs come LAST so they override any stale
    # ContainerBindings rows still pointing at the pre-2026-05-19 shared
    # 172.20.0.X fc-bridge. Manifest §5.1 #24. The slug gates the
    # ops_center self-bootstrap loop (see platform_urls_map docs).
    |> Map.merge(platform_urls_map(server_name, project.slug))
    |> maybe_drop_upgrade_token(project)
  end

  # --- Stack profiles (B-4732) -------------------------------------------
  #
  # The env surface is framework-shaped: Phoenix needs PHX_SERVER/PHX_HOST
  # and BEAM distribution; Laravel reads discrete DB_* keys and freezes
  # config at boot; Next.js is NODE_ENV + PORT-native; Flask is env +
  # app factory. `profile_core/3` is the ONLY place that branches on
  # stack for core keys — everything downstream (bindings, heartbeat,
  # platform URLs, observation vars) is stack-agnostic. The :phoenix
  # branch is byte-identical to the pre-profile core map, so existing
  # projects' env files and config hashes do not move.

  @doc "The framework profile of a project (legacy rows without `:stack` are :phoenix)."
  @spec stack_of(map()) :: atom()
  def stack_of(project) do
    case Map.get(project, :stack) do
      stack
      when stack in [:phoenix, :otp, :laravel, :php_plain, :nextjs, :flask, :static, :custom] ->
        stack

      stack when is_binary(stack) ->
        case String.to_existing_atom(stack) do
          s when s in [:phoenix, :otp, :laravel, :php_plain, :nextjs, :flask, :static, :custom] ->
            s

          _ ->
            :phoenix
        end

      _ ->
        :phoenix
    end
  rescue
    ArgumentError -> :phoenix
  end

  @doc """
  Database engine for a project: explicit `config["db_engine"]` wins
  (`"mariadb"`/`"mysql"`/`"postgresql"`), else the stack default —
  MariaDB for the PHP/Node fleets, PostgreSQL otherwise.
  """
  @spec db_engine_of(map()) :: :postgresql | :mariadb
  def db_engine_of(project) do
    case get_in(project, [Access.key(:config), Access.key("db_engine")]) do
      engine when engine in ["mariadb", "mysql"] ->
        :mariadb

      "postgresql" ->
        :postgresql

      _ ->
        case stack_of(project) do
          s when s in [:laravel, :php_plain, :nextjs] -> :mariadb
          _ -> :postgresql
        end
    end
  end

  @doc """
  B-57: the APP_ENV a laravel/php_plain project runs as, from its environment
  (B-5260): a test project runs as its `app_environment_name` or "staging";
  live and unset projects run as "production". Not overridable from
  `project.config`. Returns `{value, source}` for get_env via `app_env_source/1`.
  """
  @spec app_env(map()) :: String.t()
  def app_env(project), do: project |> app_env_source() |> elem(0)

  @spec app_env_source(map()) :: {String.t(), :default | :test_default | :test_custom}
  def app_env_source(%{environment: :test, app_environment_name: name}) when is_binary(name) and name != "",
    do: {name, :test_custom}

  def app_env_source(%{environment: :test}), do: {"staging", :test_default}
  def app_env_source(_project), do: {"production", :default}

  @doc """
  B-64: `OPS_CENTER_ENVIRONMENT` and `OPS_CENTER_ENV_PAIR` for a project.

    * a test project: `test`, plus its live twin's slug as the pair when linked;
    * a live project linked to a test project: `live`, and its own slug;
    * an unset or unlinked live project: nothing (their env and config hash
      stay what they were before B-64).

  The opscenter-runtime (1.6.0+) JSON shippers put both on every log line as
  `environment` / `env_pair`.
  """
  @spec environment_map(map()) :: %{optional(String.t()) => String.t()}
  def environment_map(%{environment: :test, slug: slug}) when is_binary(slug) do
    case OpsCenter.Environments.live_of(slug) do
      %{slug: live} when is_binary(live) ->
        %{"OPS_CENTER_ENVIRONMENT" => "test", "OPS_CENTER_ENV_PAIR" => live}

      _ ->
        %{"OPS_CENTER_ENVIRONMENT" => "test"}
    end
  end

  def environment_map(%{environment: :live, environment_of: of, slug: slug})
      when is_binary(of) and of != "" and is_binary(slug),
      do: %{"OPS_CENTER_ENVIRONMENT" => "live", "OPS_CENTER_ENV_PAIR" => slug}

  def environment_map(_project), do: %{}

  # MariaDB HAProxy frontend on the fc-bridge gateway (roles/mariadb).
  @mariadb_port 3306

  defp profile_core(project, server_name, pb_ip) do
    base = %{
      "PORT" => to_string(project.port || profile_default_port(stack_of(project))),
      "SERVER_NAME" => server_name,
      # B-26: "test" unless the project is marked live (or is a platform
      # project); the runtime libraries show a TEST banner from it.
      "OPS_CENTER_STAGE" => OpsCenter.Projects.Stage.of(project)
    }

    # B-64: the environment and pair identity for the log shippers. Empty for
    # unset and unlinked live projects, so their env stays byte-identical.
    base = Map.merge(base, environment_map(project))

    case stack_of(project) do
      stack when stack in [:phoenix, :otp] ->
        Map.merge(base, %{
          "PHX_SERVER" => "true",
          "PHX_HOST" => project.domain,
          "SYSLOG_HOST" => pb_ip,
          "VICTORIALOGS_URL" => "http://#{pb_ip}:9428"
        })

      :laravel ->
        Map.merge(base, %{
          "APP_ENV" => app_env(project),
          "APP_URL" => "https://#{project.domain}",
          # ops-center/runtime defines it (UDP syslog to SYSLOG_HOST); Laravel's
          # own `syslog` channel is local and the guest runs no syslog daemon.
          "LOG_CHANNEL" => "opscenter",
          "REDIS_HOST" => pb_ip,
          "REDIS_PORT" => "6379",
          "REDIS_USERNAME" => project.slug,
          "SYSLOG_HOST" => pb_ip,
          "VICTORIALOGS_URL" => "http://#{pb_ip}:9428"
        })

      :nextjs ->
        Map.merge(base, %{
          "NODE_ENV" => "production",
          "REDIS_HOST" => pb_ip,
          "REDIS_PORT" => "6379",
          "REDIS_USERNAME" => project.slug,
          "HOSTNAME" => "0.0.0.0",
          "SYSLOG_HOST" => pb_ip,
          "VICTORIALOGS_URL" => "http://#{pb_ip}:9428"
        })

      :flask ->
        Map.merge(base, %{
          "PYTHONUNBUFFERED" => "1",
          "REDIS_HOST" => pb_ip,
          "REDIS_PORT" => "6379",
          "REDIS_USERNAME" => project.slug,
          "SYSLOG_HOST" => pb_ip,
          "VICTORIALOGS_URL" => "http://#{pb_ip}:9428"
        })

      :php_plain ->
        Map.merge(base, %{
          "APP_ENV" => app_env(project),
          "REDIS_HOST" => pb_ip,
          "REDIS_PORT" => "6379",
          "REDIS_USERNAME" => project.slug,
          "SYSLOG_HOST" => pb_ip,
          "VICTORIALOGS_URL" => "http://#{pb_ip}:9428"
        })

      :static ->
        base

      :custom ->
        Map.merge(base, %{
          "SYSLOG_HOST" => pb_ip,
          "VICTORIALOGS_URL" => "http://#{pb_ip}:9428"
        })
    end
  end

  defp profile_default_port(:nextjs), do: 3000
  defp profile_default_port(:flask), do: 8000
  defp profile_default_port(stack) when stack in [:laravel, :php_plain, :static], do: 8080
  defp profile_default_port(_stack), do: 4000

  # BEAM distribution env exists only for Elixir stacks. Everything else
  # is stateless-per-request or brings its own clustering; emitting
  # RELEASE_NODE/CLUSTER_* at a php-fpm worker would be noise at best.
  defp profile_cluster(project, server_name, opts) do
    case stack_of(project) do
      stack when stack in [:phoenix, :otp] -> cluster_map(project, server_name, opts)
      _ -> %{}
    end
  end

  # B-1613 / B-085: ops_center is the ISSUER of sealed bundles and fetches none
  # (platform_urls_map/2 withholds OPS_CENTER_URL from it on purpose). A
  # `via: :bundle` binding on ops_center therefore reaches NOTHING — and for
  # DB_PASSWORD that means no DATABASE_URL, and runtime.exs raises at boot: a
  # control-plane blackout on the next env write. That trap sat hidden behind a
  # frozen env file from 2026-09-10 to 09-27. For the issuer only, bundle
  # bindings are delivered on disk (exactly where they already were).
  defp issuer_bindings(%{slug: "ops_center"}, env_file, bundle), do: Map.merge(bundle, env_file)
  defp issuer_bindings(_project, env_file, _bundle), do: env_file

  @doc """
  Build the bundle-only secrets map for a project: only `:bundle`
  ContainerBindings, plus any computed vars derived from bundle secrets
  (e.g. `DATABASE_URL` when `DB_PASSWORD` is a bundle binding).

  This is what gets sealed into `VmBootToken.sealed_bundle`.
  OpsCenter.Runtime fetches it at boot and applies each key via
  `System.put_env/2` so `runtime.exs` reads succeed — without the
  values ever touching the on-disk env file.
  """
  @spec bundle_secrets_map(map(), String.t(), keyword()) :: %{optional(String.t()) => String.t()}
  def bundle_secrets_map(%{} = project, server_name, opts \\ []) when is_binary(server_name) do
    {_env_file_bindings, bundle_bindings} = ContainerSecretResolver.resolve_split(project.slug)

    pb_ip = pgbouncer_ip(server_name)
    db_password = Map.get(bundle_bindings, "DB_PASSWORD")

    %{}
    |> maybe_put_database_url(project, db_password, pb_ip)
    |> maybe_put_replica_database_url(project, db_password, pb_ip)
    |> Map.merge(extras_map(bundle_bindings))
    |> maybe_put_bundle_cookie(bundle_bindings)
    |> Map.merge(observation_map(opts))
    |> maybe_drop_upgrade_token(project)
  end

  # B-1449 (SDK-01a/PROD-03): UPGRADE_AUTH_TOKEN authorises in-place code
  # replacement against the control plane, and production env files for three
  # projects share one value. A binding minted by the legacy
  # `Release.setup_upgrade_token/0` reaches a project's env only when the
  # project explicitly opts in via its config (`"OPS_CENTER_RUNTIME" =>
  # "enabled"` — see upgrade_opt_in?/1).
  # Existing binding rows are left in place — removal/revocation is the
  # rotation work (B-1452/B-1453), not a delete here.
  defp maybe_drop_upgrade_token(map, project) do
    if upgrade_opt_in?(project) do
      map
    else
      Map.delete(map, "UPGRADE_AUTH_TOKEN")
    end
  end

  # B-4731: the runtime opt-in key is "OPS_CENTER_RUNTIME" (the integration
  # layer's name since the outright rename; the pre-rename fleet used a
  # legacy spelling and was migrated project-by-project at cutover).
  defp upgrade_opt_in?(project) do
    Map.get(project.config || %{}, "OPS_CENTER_RUNTIME") == "enabled"
  end

  # RELEASE_COOKIE is a @core_key, so extras_map drops it — but it is the one
  # core key allowed via :bundle (ValidateViaNotBootCritical): OpsCenter.Runtime
  # applies it with :erlang.set_cookie/1 during bootstrap!/0, before
  # Cluster.Connector opens any connection, so it can ride the sealed bundle and
  # never touch disk. Carry it through explicitly when bound via :bundle.
  defp maybe_put_bundle_cookie(map, bundle_bindings) do
    case Map.get(bundle_bindings, "RELEASE_COOKIE") do
      cookie when is_binary(cookie) -> Map.put(map, "RELEASE_COOKIE", cookie)
      _ -> map
    end
  end

  @doc """
  Build the platform (non-secret) portion of the env map for a project
  on a given server. Excludes any keys derived from secret bindings
  (`ContainerSecretResolver`). Used by `ConfigHash` to include
  platform-level env changes (URL constants, cluster derivation logic,
  etc.) in `desired_config_hash` — B-016.

  Safe to call from config-hash computation because it never touches
  plaintext secret values.
  """
  @spec platform_env_map(map(), String.t()) :: %{optional(String.t()) => String.t()}
  def platform_env_map(%{} = project, server_name) when is_binary(server_name) do
    pb_ip = pgbouncer_ip(server_name)

    core = profile_core(project, server_name, pb_ip)

    core
    |> maybe_put_remote_vlogs(project)
    |> maybe_put_check_origin(project)
    # No database URL — that requires DB_PASSWORD from secret bindings
    |> Map.merge(heart_map(project))
    |> Map.merge(profile_cluster(project, server_name, []))
    |> Map.merge(fusebox_map(project))
    # B-016 hash surface is placement-blind (pre-existing); render the
    # default-placement grant so the flag-on project's hash reflects the
    # credential build_map emits for the default placement.
    |> Map.merge(heartbeat_map(project, server_name, "default"))
    |> Map.merge(domains_map(project))
    |> Map.merge(step_timings_map(project))
    |> Map.merge(ssh_cert_map(project))
    |> Map.merge(github_token_map(project))
    |> Map.merge(dev_secrets_map(project))
    |> Map.merge(build_worker_map(project))
    |> Map.merge(meilisearch_map(project, pb_ip))
    |> Map.merge(platform_urls_map(server_name, project.slug))
  end

  # OPS_CENTER_URL / VM_CALLBACK_URL / BUILD_AGENT_* / FC_BUILD_VM_IP — all
  # derived from canonical infrastructure rather than passed through
  # bindings or runtime.exs defaults. This is the structural fix for the
  # `BUILD_AGENT_CALLBACK_URL=http://172.20.0.12:4000` leakage we saw
  # on both server1 and server2 ops_center.env files post-migration.
  #
  # The OpsCenter URL is the public HAProxy address — survives every
  # per-deploy VM IP shift in the pool. Tenant projects (app_a,
  # blog, app_c, build_agent) all dial this URL.
  #
  # OpsCenter itself is the ISSUER of that URL. If we emit OPS_CENTER_URL
  # / VM_CALLBACK_URL for the ops_center project, OpsCenter.Runtime's
  # Application.start auto-calls bootstrap!/0 which dials the URL —
  # producing a "fetch sealed bundle from yourself before Phoenix has
  # started" crash loop. Suppress those two keys for the ops_center
  # project specifically; the BUILD_AGENT_* / FC_BUILD_VM_IP keys are
  # still useful (ops_center dispatches build requests to build_agent).
  defp platform_urls_map(server_name, project_slug) do
    build_ip = build_agent_host_ip(server_name)

    base = %{
      "BUILD_AGENT_CALLBACK_URL" => OpsCenter.Site.public_url(),
      "BUILD_AGENT_URL" => "http://#{build_ip}:4001",
      "FC_BUILD_VM_IP" => build_ip
    }

    if project_slug == "ops_center" do
      base
    else
      Map.merge(base, %{
        "OPS_CENTER_URL" => OpsCenter.Site.public_url(),
        "VM_CALLBACK_URL" => OpsCenter.Site.public_url()
      })
    end
  end

  # The build_agent VM is a fleet-wide singleton pinned to the build server
  # (manifest §2.2). Every project's VM dials this one address regardless of
  # which server it runs on — cross-host callers reach it transparently over
  # wg0. Sourced from `FirecrackerManager.build_vm_ip/0` (config `:build_vm_ip`,
  # `FC_BUILD_VM_IP`) so the build VM can be repointed (e.g. server1 → server4
  # at cutover) without a code change. `name` is ignored — it is not per-server.
  defp build_agent_host_ip(_name), do: FirecrackerManager.build_vm_ip()

  # Bake the in-VM HeartbeatSender wiring into every project's env
  # file. The HeartbeatSender in each app reads these three vars at
  # runtime; if any are blank, it logs and skips its tick (so older
  # builds without a HeartbeatSender just ignore them harmlessly).
  # Token reuses the same shared bearer used by build_agent + fusebox
  # HeartbeatPump so OpsCenter only has one secret to rotate.
  #
  # B-1452 slice 3: when the project opts in via config
  # (`"CAPABILITY_GRANTS" => "enabled"`), HEARTBEAT_TOKEN becomes a
  # per-(project, server, placement) capability grant instead of the
  # shared bearer — issued idempotently so re-renders keep the SAME
  # credential (a regen that rotated the token would restart the VM).
  # INTERNAL_API_TOKEN is left out (B-3266, see `omit_shared_bearer?/1`;
  # ops_center itself and `"INTERNAL_API_TOKEN_ENV" => "keep"` retain it): the heartbeat path
  # is subject-bound immediately (the in-VM sender reads
  # HEARTBEAT_TOKEN), while build-queue/artifact callers migrate per
  # endpoint in the measured-inventory step. Flag OFF (every project
  # today) is BYTE-IDENTICAL to the pre-slice-3 map — B-815: any
  # env-output change silently schedules a fleet-wide restart wave.
  defp heartbeat_map(project, server_name, placement_name) do
    base = %{
      "HEARTBEAT_ENDPOINT" => "#{OpsCenter.Site.public_url()}/api/internal/heartbeat",
      "HEARTBEAT_PROJECT_SLUG" => project.slug
    }

    shared = internal_api_token()

    if capability_grants_enabled?(project) do
      grant_token = CapabilityGrants.heartbeat_env_token(project, server_name, placement_name)

      omit? = omit_shared_bearer?(project)

      # B-4841: when the shared bearer is being kept out of this VM, a failed
      # grant issuance must not smuggle it back in as HEARTBEAT_TOKEN — the
      # heartbeat fails visibly instead (fail closed).
      base
      |> maybe_put_value("HEARTBEAT_TOKEN", grant_token || if(omit?, do: nil, else: shared))
      |> maybe_put_value("INTERNAL_API_TOKEN", if(omit?, do: nil, else: shared))
    else
      if is_binary(shared) and shared != "" do
        base
        |> Map.put("HEARTBEAT_TOKEN", shared)
        |> Map.put("INTERNAL_API_TOKEN", shared)
      else
        base
      end
    end
  end

  # B-1971: the custom-domain API (`/api/internal/projects/:slug/domains`)
  # accepts ONLY the project's own `:project_domains` capability grant — the
  # shared INTERNAL_API_TOKEN every VM holds let coding_agent's VM add and remove
  # app_b's production domains. Delivered as OPS_CENTER_DOMAINS_TOKEN
  # to projects that opt in (`"DOMAIN_ONBOARDING" => "enabled"`); every other
  # project's map is byte-identical (B-815: an env change is a restart wave).
  defp domains_map(project) do
    if Map.get(project.config || %{}, "DOMAIN_ONBOARDING") == "enabled" do
      maybe_put_value(
        %{},
        "OPS_CENTER_DOMAINS_TOKEN",
        CapabilityGrants.domains_env_token(project)
      )
    else
      %{}
    end
  end

  # B-2321: the harness gate runner (coding_agent) posts gate step timings and
  # reads them back to size its gate deadline. The endpoint accepts ONLY a
  # `:gate_runner` grant, delivered as OPS_CENTER_STEP_TIMINGS_TOKEN to projects
  # that opt in (`"GATE_TIMINGS" => "enabled"`). Every other project's map is
  # byte-identical (B-815).
  defp step_timings_map(project) do
    if Map.get(project.config || %{}, "GATE_TIMINGS") == "enabled" do
      maybe_put_value(
        %{},
        "OPS_CENTER_STEP_TIMINGS_TOKEN",
        CapabilityGrants.step_timings_env_token(project)
      )
    else
      %{}
    end
  end

  # B-1452: `POST /api/internal/ssh-cert` mints NOPASSWD-sudo `ops-agent`
  # host certs, so it accepts ONLY an `:ssh_cert_minter` grant, delivered as
  # OPS_CENTER_SSH_CERT_TOKEN to projects that opt in (`"SSH_CERT_MINT" =>
  # "enabled"`, coding_agent). Every other project's map is byte-identical
  # (B-815).
  defp ssh_cert_map(project) do
    if Map.get(project.config || %{}, "SSH_CERT_MINT") == "enabled" do
      maybe_put_value(
        %{},
        "OPS_CENTER_SSH_CERT_TOKEN",
        CapabilityGrants.ssh_cert_env_token(project)
      )
    else
      %{}
    end
  end

  # B-54: `POST /api/internal/github-token` hands out narrow GitHub tokens from
  # OpsCenter's App, so it accepts ONLY a `:github_token_minter` grant,
  # delivered as OPS_CENTER_GITHUB_TOKEN_GRANT to projects that opt in
  # (`"GITHUB_MINT" => "enabled"`, the Agents add-on). Every other project's
  # map is byte-identical (B-815). B-5306: renamed from GITHUB_TOKEN_MINT,
  # which set_config_key refuses as secret-shaped; the old name still works.
  @github_mint_keys ["GITHUB_MINT", "GITHUB_TOKEN_MINT"]

  defp github_token_map(project) do
    config = project.config || %{}

    if Enum.any?(@github_mint_keys, &(Map.get(config, &1) == "enabled")) do
      maybe_put_value(
        %{},
        "OPS_CENTER_GITHUB_TOKEN_GRANT",
        CapabilityGrants.github_token_env_token(project)
      )
    else
      %{}
    end
  end

  # B-19: `POST /api/internal/dev-secrets/:slug` hands out a project's dev
  # secrets, so it accepts ONLY a `:dev_secrets_reader` grant, delivered as
  # OPS_CENTER_DEV_SECRETS_GRANT to projects that opt in
  # (`"DEV_SECRETS" => "enabled"`, the Agents add-on). Every other project's
  # map is unchanged.
  defp dev_secrets_map(project) do
    if Map.get(project.config || %{}, "DEV_SECRETS") == "enabled" do
      maybe_put_value(
        %{},
        "OPS_CENTER_DEV_SECRETS_GRANT",
        CapabilityGrants.dev_secrets_env_token(project)
      )
    else
      %{}
    end
  end

  # B-1452: the build-queue and artifact endpoints accept a `:build_worker`
  # grant, delivered as OPS_CENTER_BUILD_TOKEN to projects that opt in
  # (`"BUILD_WORKER" => "enabled"`, build_agent). Every other project's map is
  # byte-identical (B-815).
  defp build_worker_map(project) do
    if Map.get(project.config || %{}, "BUILD_WORKER") == "enabled" do
      maybe_put_value(
        %{},
        "OPS_CENTER_BUILD_TOKEN",
        CapabilityGrants.build_worker_env_token(project)
      )
    else
      %{}
    end
  end

  # B-4841: grants are the install default. A project opts out with
  # `"CAPABILITY_GRANTS" => "disabled"`; an install that still wants the old
  # per-project opt-in sets `:capability_grants_default` to `:disabled`
  # (env CAPABILITY_GRANTS_DEFAULT=disabled), and then only
  # `"CAPABILITY_GRANTS" => "enabled"` turns grants on.
  defp capability_grants_enabled?(project) do
    case Map.get(project.config || %{}, "CAPABILITY_GRANTS") do
      "enabled" -> true
      "disabled" -> false
      _ -> Application.get_env(:ops_center, :capability_grants_default, :enabled) == :enabled
    end
  end

  # B-3266 step 2: a grant-enabled project's apps no longer read the shared
  # bearer (no tenant app does; see the ticket), so it stops receiving it as
  # INTERNAL_API_TOKEN. This is the default for every grant-enabled project
  # except ops_center itself, which reads its own INTERNAL_API_TOKEN to verify
  # callers. `"INTERNAL_API_TOKEN_ENV" => "keep"` opts a project back in.
  #
  # The removal does NOT move `desired_config_hash` (ConfigHash hashes the
  # omitted value through `hash_stand_ins/1`), so it forces no apply_config
  # restart wave (B-815): each project drops the token on its next natural
  # deploy, when apply_version rewrites the env file. Without grants the shared
  # bearer IS the heartbeat credential, so nothing is omitted there.
  @keeps_shared_bearer ~w(ops_center)

  defp omit_shared_bearer?(project) do
    case Map.get(project.config || %{}, "INTERNAL_API_TOKEN_ENV") do
      "keep" -> false
      "omit" -> true
      _ -> project.slug not in @keeps_shared_bearer
    end
  end

  @doc """
  Values `ConfigHash` hashes in place of env keys that `platform_env_map/2`
  leaves out on purpose, so leaving them out does not by itself move
  `desired_config_hash`.

  Today: the shared INTERNAL_API_TOKEN a grant-enabled project no longer
  receives (B-3266). The hash keeps seeing it, so its removal arrives with
  each project's next deploy instead of as a fleet-wide apply_config wave,
  and a rotation of the shared bearer still restarts those projects, as
  before. That is the conservative side: stale-but-unused beats unrestarted.
  """
  @spec hash_stand_ins(map()) :: %{optional(String.t()) => String.t()}
  def hash_stand_ins(%{} = project) do
    shared = internal_api_token()

    if capability_grants_enabled?(project) and omit_shared_bearer?(project) and
         is_binary(shared) and shared != "" do
      %{"INTERNAL_API_TOKEN" => shared}
    else
      %{}
    end
  end

  defp maybe_put_value(map, key, value) when is_binary(value) and value != "", do: Map.put(map, key, value)

  defp maybe_put_value(map, _key, _), do: map

  # heartbeat_map/3 writes INTERNAL_API_TOKEN from the RUNNING ops_center's own
  # OS env, after the bindings. For ops_center that handed its old value back
  # to itself on every env build, so a rotated binding never arrived. An
  # explicit binding is the source of truth and wins. Before a rotation both
  # hold the same value, so the output does not move.
  defp keep_bound_internal_token(map, bindings) do
    case Map.get(bindings, "INTERNAL_API_TOKEN") do
      value when is_binary(value) and value != "" -> Map.put(map, "INTERNAL_API_TOKEN", value)
      _ -> map
    end
  end

  defp internal_api_token do
    System.get_env("INTERNAL_API_TOKEN") || System.get_env("HEARTBEAT_TOKEN")
  end

  # FUSEBOX_COOKIE + RECONCILER_MODE are required by ops_center itself so the
  # new in-VM BEAM can cluster with the bare-metal fusebox node and the
  # reconciler runs in :authoritative (vs the default :shadow). Read from
  # the controlling BEAM's own OS env — that's where they're set today —
  # and propagate to the new VM so deploys are stable across a respawn.
  # No-op for any other project (bindings remain the canonical surface).
  defp fusebox_map(%{slug: "ops_center"}) do
    %{}
    |> maybe_put_obs("FUSEBOX_COOKIE", System.get_env("FUSEBOX_COOKIE"))
    |> maybe_put_obs("RECONCILER_MODE", System.get_env("RECONCILER_MODE"))
  end

  defp fusebox_map(_), do: %{}

  # Per-project env profiles (deployment config, default none):
  #
  #     config :ops_center, :project_env_profiles, %{
  #       "my_app" => %{
  #         role: "web",              # code-pinned APP_ROLE (see below)
  #         meilisearch: true,        # shared Meilisearch frontend + snapshot gate
  #         heart_beat_timeout: 300,  # seconds; bursty I/O-heavy nodes
  #         env: %{"KEY" => "value"}  # plaintext, non-secret extras
  #       }
  #     }
  #
  # Secrets never go here — they are delivered as secret bindings.
  defp env_profile(%{slug: slug}) do
    :ops_center
    |> Application.get_env(:project_env_profiles, %{})
    |> Map.get(slug, %{})
  end

  defp env_profile(_), do: %{}

  defp meilisearch_map(project, pb_ip) do
    profile = env_profile(project)

    meili =
      if profile[:meilisearch] do
        %{
          # Shared HAProxy :7700 frontend; the app may derive a node-local
          # container from SERVER_NAME when it serves/builds.
          "MEILISEARCH_HOST" => "http://#{pb_ip}:7700",
          # Daily content-addressed snapshot producer — a host-readiness gate,
          # declarative so a regen can't wipe it.
          "MEILISEARCH_SNAPSHOT_ENABLED" => "true"
        }
      else
        %{}
      end

    meili
    |> Map.merge(Map.new(profile[:env] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end))
    |> maybe_put_profile_role(project, profile[:role])
  end

  # The node IDENTITY (role) of a profiled project is CODE/CONFIG-pinned, never
  # read from the DB config, so an edited Project.config can't silently turn a
  # web node into a writer/builder. Under composition materialization MULTIPLE
  # roles run under one slug, so the role is authoritative from the PLACEMENT
  # (`Placements.env_overlay/3`) and nothing is pinned here.
  defp maybe_put_profile_role(env, _project, nil), do: env

  defp maybe_put_profile_role(env, project, role) do
    if Composition.materialization_enabled?(project),
      do: env,
      else: RoleEnv.put_role(env, role)
  end

  defp extras_map(bindings) do
    bindings
    |> Enum.reject(fn {k, _} -> k in @core_keys end)
    |> Map.new()
  end

  # Operator-set non-secret env from Project.config (a JSON map). Stringified on
  # both sides so the YAML/JSON shape doesn't leak atoms/integers into the env
  # file. Empty/missing → no-op.
  defp config_map(%{config: config}) when is_map(config) do
    Map.new(config, fn {k, v} -> {to_string(k), to_string(v)} end)
  end

  defp config_map(_), do: %{}

  # fc-bridge gateway = PgBouncer / syslog / VictoriaLogs host for a server.
  # Derived from the server index (Topology); falls back to server1's gateway
  # for any non-`serverN` name so a malformed server never produces a nil host.
  defp pgbouncer_ip(name), do: Topology.pgbouncer_ip(name) || Topology.pgbouncer_ip(Topology.default_server())

  # B-317: the endpoint address must be the peer's FC-BRIDGE IP, not its
  # WireGuard IP.
  #
  # VictoriaLogs binds its two listeners to two DIFFERENT addresses (see
  # `roles/victorialogs/defaults/main.yml`):
  #
  #     victorialogs_listen:        {{ fc_bridge_ip }}:9428   <- HTTP query API
  #     victorialogs_syslog_listen: {{ wireguard_ip }}:5140   <- syslog ingest
  #
  # This built `http://<wireguard_ip>:9428` — the WireGuard address with the
  # HTTP port. Nothing has ever listened there, so every cross-host log query
  # in the fleet failed to connect, always. Verified live 2026-07-30: from both
  # server4's host and the ops_center VM, `10.80.{6,7}.1:9428` returns 000 and
  # `172.20.{1,2,3}.1:9428` returns 200. The fc-bridge `/24`s are routed over
  # wg0 (B-400), so the corrected address is reachable from a VM as well.
  #
  # It stayed invisible because `Client.query_cluster/2` returns partial results
  # as `{:ok, merged, errors}` and its callers dropped `errors`: a fan-out where
  # every remote failed is indistinguishable from one that found nothing. The
  # local ops_center nodes on server4/5 answer over erpc, not this HTTP path, so
  # the fleet's two oldest hosts stayed queryable and masked the breakage — it
  # only became load-bearing when server6/server7 joined carrying workloads with
  # no ops_center node to ask.
  #
  # Note the local `VICTORIALOGS_URL` above already uses the fc-bridge IP
  # (`pgbouncer_ip/1`); this makes remote agree with local.
  defp maybe_put_remote_vlogs(map, project) do
    targets = project.target_servers || configured_servers()

    case configured_servers() -- targets do
      [] ->
        map

      remotes ->
        endpoints =
          Enum.map_join(remotes, ",", fn s -> "#{s}=http://#{pgbouncer_ip(s)}:9428" end)

        Map.put(map, "VICTORIALOGS_REMOTE_ENDPOINTS", endpoints)
    end
  end

  defp maybe_put_check_origin(map, project) do
    all = Enum.uniq([project.domain | project.domains || []])

    if length(all) > 1 do
      origins = Enum.map_join(all, ",", &"https://#{&1}")
      Map.put(map, "CHECK_ORIGIN", origins)
    else
      map
    end
  end

  defp maybe_put_database_url(map, _project, nil, _), do: map

  # build_agent does not own a database — it writes to the *ops_center* DB as the
  # scoped `build_agent_writer` role (B-022 direct artifact writes). The generic
  # slug/database_name URL below would produce `ecto://build_agent:…/none`, so
  # build it explicitly here. Password comes from the :bundle DB_PASSWORD binding.
  defp maybe_put_database_url(map, %{slug: "build_agent"}, db_password, pb_ip) when is_binary(db_password) do
    encoded = URI.encode_www_form(db_password)

    Map.put(
      map,
      "DATABASE_URL",
      "ecto://build_agent_writer:#{encoded}@#{pb_ip}:#{@pgbouncer_port}/ops_center"
    )
  end

  # B-4732: engine dispatch. PostgreSQL keeps the historical ecto:// URL
  # (Phoenix/Ecto); MariaDB gets mysql:// DATABASE_URL for URL-native
  # clients (Prisma) PLUS the discrete DB_* keys Laravel/PDO read —
  # Laravel never reads DATABASE_URL by default.
  defp maybe_put_database_url(map, project, db_password, pb_ip) when is_binary(db_password) do
    case db_engine_of(project) do
      :mariadb -> put_mariadb_env(map, project, db_password, pb_ip)
      :postgresql -> put_postgres_env(map, project, db_password, pb_ip)
    end
  end

  # A non-binary db_password is a bad secret (e.g. someone stored an atom or
  # term that decrypts to a non-string). URI.encode_www_form/1 would raise
  # FunctionClauseError, which propagates through Secrets.issue_boot_token
  # and crashes the reconciler actuator. Skip the URL — the reconciler will
  # surface the missing DATABASE_URL via a downstream apply failure rather
  # than blow up here.
  defp maybe_put_database_url(map, project, db_password, _pb_ip) do
    require Logger

    Logger.error(
      "EnvBuilder: refusing to build DATABASE_URL for #{project.slug}; " <>
        "db_password is not a binary (got #{inspect(db_password)})"
    )

    map
  end

  defp put_postgres_env(map, project, db_password, pb_ip) do
    encoded = URI.encode_www_form(db_password)
    db_user = project.slug

    url =
      case stack_of(project) do
        # Non-Ecto PostgreSQL clients (Flask/SQLAlchemy/psycopg) expect the
        # standard scheme; Ecto stacks keep the historical ecto:// form.
        :flask ->
          "postgresql://#{db_user}:#{encoded}@#{pb_ip}:#{@pgbouncer_port}/#{project.database_name}"

        _ ->
          "ecto://#{db_user}:#{encoded}@#{pb_ip}:#{@pgbouncer_port}/#{project.database_name}"
      end

    Map.put(map, "DATABASE_URL", url)
  end

  defp put_mariadb_env(map, project, db_password, pb_ip) do
    encoded = URI.encode_www_form(db_password)

    map
    |> Map.put(
      "DATABASE_URL",
      "mysql://#{project.slug}:#{encoded}@#{pb_ip}:#{@mariadb_port}/#{project.database_name}"
    )
    |> Map.merge(%{
      "DB_CONNECTION" => "mysql",
      "DB_HOST" => pb_ip,
      "DB_PORT" => to_string(@mariadb_port),
      "DB_DATABASE" => project.database_name,
      "DB_USERNAME" => project.slug,
      "DB_PASSWORD" => db_password,
      # php_plain getenv-shim names (mantra-style constants bridges).
      "DB_SERVER" => pb_ip,
      "DB_NAME" => project.database_name
    })
  end

  # B-596: REPLICA_DATABASE_URL — a second, read-only DATABASE_URL pointed at the
  # host's `pg_replica_proxy` (:6433, a Patroni /replica-following HAProxy)
  # instead of PgBouncer/leader (:6432). app_a's the app's read-replica repo
  # uses it to offload lag-tolerant analytical reads off the single Patroni
  # leader. Same user/db/password as DATABASE_URL — only the port differs.
  # Emitted ONLY for projects opted in via `config["enable_read_replica"]`, so
  # every other project's env (and desired_config_hash) stays byte-identical.
  defp maybe_put_replica_database_url(map, _project, nil, _pb_ip), do: map

  defp maybe_put_replica_database_url(map, project, db_password, pb_ip) when is_binary(db_password) do
    # PostgreSQL-only: the read-replica proxy is Patroni-shaped. MariaDB
    # replicas sit behind the same :3306 frontend (master-routed), so a
    # second URL would be a distinction without a difference (B-4732).
    if replica_read_enabled?(project) and is_binary(project.database_name) and
         db_engine_of(project) == :postgresql do
      encoded = URI.encode_www_form(db_password)

      url =
        "ecto://#{project.slug}:#{encoded}@#{pb_ip}:#{@replica_port}/#{project.database_name}"

      Map.put(map, "REPLICA_DATABASE_URL", url)
    else
      map
    end
  end

  defp maybe_put_replica_database_url(map, _project, _db_password, _pb_ip), do: map

  # Accept both the JSON boolean `true` and the string "true": operator-set
  # Project.config flags land as plaintext strings (set via set_config_key /
  # Tier-3 config, e.g. MEILISEARCH_SNAPSHOT_ENABLED="true"), so a strict
  # `== true` would silently never fire on the real activation path.
  defp replica_read_enabled?(%{config: config}) when is_map(config), do: config["enable_read_replica"] in [true, "true"]

  defp replica_read_enabled?(_), do: false

  # ARTIFACT_HASH + CONFIG_HASH let the in-release HeartbeatSender
  # report what artifact + config it actually loaded. Without these the
  # reconciler can't ever observe `desired_version == observed_version`,
  # so the project sits in `:apply_version` forever even after a
  # successful deploy.
  defp observation_map(opts) do
    %{}
    |> maybe_put_obs("ARTIFACT_HASH", Keyword.get(opts, :artifact_hash))
    |> maybe_put_obs("CONFIG_HASH", Keyword.get(opts, :config_hash))
  end

  defp maybe_put_obs(map, _key, nil), do: map
  defp maybe_put_obs(map, key, value), do: Map.put(map, key, value)

  # (the `(_, nil, _)` clause was unreachable: callers never pass a nil server
  # name — Elixir 1.20's type system flags it)
  # B-409: once composition materialization is on, the project runs N co-located,
  # differently-pinned placements, so cluster identity is PER-PLACEMENT — each VM's
  # RELEASE_NODE is its own placement's node@ip and CLUSTER_NODES spans the whole
  # family (so the B-399 connector reaches every role). Gated on the flag → dormant
  # (legacy per-server path) for every project today.
  defp cluster_map(project, server_name, opts) do
    if Composition.materialization_enabled?(project) do
      placement_cluster_map(project, server_name, opts)
    else
      legacy_cluster_map(project, server_name, opts)
    end
  end

  # Per-placement cluster identity for a materialized (folded) project. Each
  # placement contributes `<release_name>_<its own pinned hash>@<its own pool ip>`,
  # so two co-located VMs on one host are distinct nodes and a pinned indexer is
  # named by ITS hash even while web rolls. Fails closed (→ static vm_ip, surfaced
  # on /drift) if this placement can't resolve its own IP.
  defp placement_cluster_map(project, server_name, opts) do
    placement_name = Keyword.get(opts, :placement_name, "default")
    release_name = project.release_name || project.slug

    intent =
      case OpsCenter.Domain.ProjectIntent.for_project(project.id, authorize?: false) do
        {:ok, i} -> i
        _ -> nil
      end

    nodes =
      project.id
      |> OpsCenter.Domain.Placement.for_project!(authorize?: false)
      |> Enum.map(fn pl ->
        placement_node(
          project,
          pl,
          release_name,
          intent,
          Keyword.put(opts, :server_name, server_name)
        )
      end)
      |> Enum.reject(&is_nil/1)

    case Enum.find(nodes, fn n -> n.server == server_name and n.name == placement_name end) do
      nil ->
        %{}

      own ->
        %{
          "RELEASE_DISTRIBUTION" => "name",
          "RELEASE_COOKIE" => env_release_cookie(project),
          "CLUSTER_IP" => own.ip,
          "RELEASE_NODE" => own.node,
          "CLUSTER_NODES" => Enum.map_join(nodes, ",", & &1.node)
        }
        |> Map.merge(self_naming_map(own.node, own.ip))
        |> drop_unset_cookie()
    end
  end

  # B-813: resolve this placement's address WITHOUT re-deriving it where a more
  # authoritative answer exists, in priority order:
  #
  #   1. `:own_ip` — the address the caller is actually configuring on this VM.
  #      The Fusebox actuator resolves the IP once (`resolve_vm_ip/4`) and hands
  #      the SAME value to both the VM and here, so RELEASE_NODE cannot name an
  #      address the VM does not hold.
  #   2. `ReplicaState.observed_ip` for a replica already running THIS version —
  #      kernel truth (manifest §1.4). A peer that is up knows its own address
  #      better than a re-derivation does.
  #   3. `NetworkPool.resolve_ip/4` — for a placement that has not started yet.
  #
  # Why this matters: `derive_ip/4` documents that its choice "stays stable as
  # long as the reserved set is stable", and B-780 unioned `outgoing_sibling_ips/3`
  # — read from live `observed_ip` — into that set. The reserved set is therefore
  # NOT stable: it changes as sibling VMs start and stop, which changes
  # `length(candidates)` and so the modulo. Two callers deriving at different
  # instants got different addresses, and app_a VMs came up with a
  # RELEASE_NODE naming an IP they did not hold — non-distributed BEAM, `rpc`
  # failing `:noconnection`, while `health: ok` stayed green because outbound
  # work needs no distribution.
  defp placement_node(project, placement, release_name, intent, opts) do
    version =
      Placements.version(project, placement.server_name, placement.name, intent).desired_version

    with true <- is_binary(version),
         {:ok, server} <- Server.by_name(placement.server_name, authorize?: false),
         {:ok, ip} <- placement_ip(project, server, placement, version, opts) do
      %{
        server: placement.server_name,
        name: placement.name,
        ip: ip,
        node: "#{release_node_name(release_name, version)}@#{ip}"
      }
    else
      _ -> nil
    end
  end

  defp placement_ip(project, server, placement, version, opts) do
    own_ip = Keyword.get(opts, :own_ip)

    own? =
      placement.server_name == Keyword.get(opts, :server_name) and
        placement.name == Keyword.get(opts, :placement_name, "default")

    # Observed truth is consulted ONLY when generating env for a real VM.
    # `ConfigHash.compute/1` hashes `platform_env_map/2`, which calls
    # `cluster_map/3` with NO opts — so the hash stays a pure function of
    # DESIRED state. Folding `observed_ip` into it would move the hash the
    # moment a VM reports its address, which the reconciler reads as config
    # drift and "fixes" with a restart, every deploy. Manifest §1.4 cuts both
    # ways: observation is the truth about what IS, and must not leak into the
    # description of what SHOULD BE.
    #
    # B-2478: that intent did not hold on its own. `NetworkPool.resolve_ip/4`
    # (the fallback below) itself reads ReplicaState — outgoing siblings and
    # held sibling addresses — so the derived IP still moved with replica rows.
    # `ConfigHash.cluster_identity/2` therefore hashes the cluster's shape
    # without addresses; keep that in mind before adding another address-bearing
    # key here.
    observed =
      if Keyword.get(opts, :prefer_observed, false) do
        observed_ip_at_version(project.id, server.id, placement.name, version)
      end

    cond do
      own? and is_binary(own_ip) -> {:ok, own_ip}
      is_binary(observed) -> {:ok, observed}
      true -> NetworkPool.resolve_ip(project.id, server.id, version, placement.name)
    end
  end

  # The address a replica is ACTUALLY on, but only when it is already running
  # the version we are naming. A replica still on the previous version reports
  # the outgoing VM's address, which must not become the incoming node name.
  # NOTE: `ReplicaState.for_replica/3` is `get?` on (project_id, server_id) only,
  # so it cannot be used here — a co-located host (app_a build + parse on
  # server7) has several rows and `get?` would pick arbitrarily. Scope by
  # placement explicitly.
  defp observed_ip_at_version(project_id, server_id, placement_name, version) do
    ReplicaState
    |> Ash.Query.filter(
      project_id == ^project_id and server_id == ^server_id and
        placement_name == ^placement_name
    )
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{observed_ip: ip, observed_version: ^version}} when is_binary(ip) and ip != "" -> ip
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # Per-project VXLAN clustering. `network_id` keys into the 10.10.<id>.0/24
  # overlay; every VM gets a cluster_tap on br-<slug> bound to that subnet.
  # Pre-2026-05-22 default for all projects.
  # B-178: the overlay address comes from `OpsCenter.Topology.project_cluster_ip/3`
  # — the SAME single source the actuator hands fusebox for the guest's eth1 —
  # so the BEAM's dist bind can never disagree with the interface again (the
  # 2026-06-12 ops_center server4 wedge: guest eth1 .165, env/dist bind .215,
  # app stuck pre-Phoenix). An unknown server yields no cluster config at all
  # (fail closed) rather than a wrong address.
  defp legacy_cluster_map(%{network_id: network_id} = project, server_name, opts) when is_integer(network_id) do
    release_name = project.release_name || project.slug
    artifact_hash = Keyword.get(opts, :artifact_hash)
    node_release_name = release_node_name(release_name, artifact_hash)
    targets = project.target_servers || [server_name]

    case Topology.project_cluster_ip(network_id, server_name, artifact_hash) do
      nil ->
        %{}

      cluster_ip ->
        cluster_nodes =
          targets
          |> Enum.map(fn s ->
            case Topology.project_cluster_ip(network_id, s, artifact_hash) do
              nil -> nil
              ip -> "#{node_release_name}@#{ip}"
            end
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.join(",")

        %{
          "RELEASE_DISTRIBUTION" => "name",
          "RELEASE_COOKIE" => env_release_cookie(project),
          "CLUSTER_IP" => cluster_ip,
          "RELEASE_NODE" => "#{node_release_name}@#{cluster_ip}",
          "CLUSTER_NODES" => cluster_nodes
        }
        |> Map.merge(self_naming_map("#{node_release_name}@#{cluster_ip}", cluster_ip))
        |> drop_unset_cookie()
    end
  end

  # WireGuard-only clustering (no per-project VXLAN). When network_id is
  # nil the project's BEAM cluster runs over the fc-bridge pool IPs —
  # each VM binds RELEASE_NODE to its own fc-bridge address, and peers
  # reach it via wg0 (host A's fc-bridge subnet is in host B's
  # AllowedIPs). Skips the cluster_map entirely if no pool data is
  # available for the project on any target server (legacy fallback —
  # avoids breaking projects that haven't been migrated to pool-based
  # IPs yet).
  defp legacy_cluster_map(%{network_id: nil} = project, server_name, opts) do
    release_name = project.release_name || project.slug
    artifact_hash = Keyword.get(opts, :artifact_hash)
    node_release_name = release_node_name(release_name, artifact_hash)
    targets = project.target_servers || [server_name]

    case wireguard_cluster_nodes(
           project,
           server_name,
           targets,
           node_release_name,
           artifact_hash,
           opts
         ) do
      {:ok, cluster_nodes, own_ip} ->
        %{
          "RELEASE_DISTRIBUTION" => "name",
          "RELEASE_COOKIE" => env_release_cookie(project),
          "CLUSTER_IP" => own_ip,
          "RELEASE_NODE" => "#{node_release_name}@#{own_ip}",
          "CLUSTER_NODES" => cluster_nodes
        }
        |> Map.merge(self_naming_map("#{node_release_name}@#{own_ip}", own_ip))
        |> drop_unset_cookie()

      :error ->
        %{}
    end
  end

  defp legacy_cluster_map(_, _, _), do: %{}

  # B-2715 (H3): the on-disk env used to fall back to `"<slug>_cookie"` when a
  # project had no `release_cookie`. Anyone who knows the slug can derive that.
  # Erlang distribution authenticates only with the cookie, and VMs on one host
  # share an unfiltered bridge, so a derivable cookie on disk is one step from
  # remote code execution in that project's BEAM.
  #
  # Now:
  #   * `release_cookie` set → rendered as before.
  #   * unset, VM project   → RELEASE_COOKIE is OMITTED from the env file. A
  #     `:bundle` RELEASE_COOKIE binding (build_agent today) still reaches the
  #     BEAM through the sealed boot bundle (`maybe_put_bundle_cookie/2`;
  #     OpsCenter.Runtime applies it before any connection opens). Without one, the
  #     release falls back to its build-time `releases/COOKIE`: shared by every
  #     replica of that artifact, so clustering still works, and not derivable
  #     from the slug.
  #   * unset, `:bare_metal` project (fusebox) → unchanged, deliberately. Its
  #     real env comes from Ansible (`roles/fusebox/templates/env.j2`), so this
  #     value is never used on a host, but it feeds ConfigHash. Changing it
  #     would flip fusebox's config hash and trigger `apply_config` into the
  #     fleet's host daemon for nothing.
  defp env_release_cookie(%{release_cookie: cookie}) when is_binary(cookie) and cookie != "", do: cookie

  defp env_release_cookie(%{deploy_strategy: :bare_metal, slug: slug}), do: "#{slug}_cookie"
  defp env_release_cookie(_project), do: nil

  defp drop_unset_cookie(%{"RELEASE_COOKIE" => nil} = map), do: Map.delete(map, "RELEASE_COOKIE")
  defp drop_unset_cookie(map), do: map

  # B-815: hand the VM what it needs to name ITSELF.
  #
  # `RELEASE_NODE_PREFIX` is the node name without the address;
  # `CLUSTER_ADDR_PREFIX` is the network to look for it on. The env.sh snippet
  # injected at image assembly (`Fusebox.Image.self_naming_snippet/0`) picks the
  # interface address matching that prefix and builds `RELEASE_NODE` from the
  # two — so a VM cannot be named after an address it does not hold (B-813).
  #
  # RELEASE_NODE / CLUSTER_IP are still emitted and still correct: they are the
  # fallback when detection finds nothing, so the worst case is exactly today's
  # behaviour.
  #
  # The prefix is a NETWORK, not "any address". An ops_center VM holds BOTH its
  # fc-bridge address and a `10.10.<id>.x` VXLAN overlay address, and must be
  # named on the overlay — so which network to cluster on stays a control-plane
  # decision, and only the address itself comes from the VM.
  # These two keys are DELIBERATELY excluded from `ConfigHash` — see
  # `self_naming_keys/0` below.
  @self_naming_keys ~w(RELEASE_NODE_PREFIX CLUSTER_ADDR_PREFIX)

  @doc """
  The self-naming keys, which `ConfigHash` drops before hashing.

  They describe how a VM should name itself *once its image carries the
  `FUSEBOX_SELF_NAME` snippet*, which is injected at image assembly. A VM
  running an image built before that snippet existed has no code to read
  them, so folding them into `desired_config_hash` would restart every
  replica in the fleet to deliver two variables nothing reads yet — and
  the rolling gate would not serialize it, because `peer_not_ready?`
  judges a peer on *version* drift, open swaps and health, none of which
  move in a config-only wave. Both replicas of a project would restart
  inside the same 60s heartbeat-staleness window, emptying the backend on
  both HAProxy edges (the 2026-06-11 / 2026-06-21 503s).

  Excluding them costs nothing: `apply_version` rewrites the env file and
  assembles the image in the same step, so the snippet and the variables
  it reads always arrive together, per project, under the rolling gate.

  Same reasoning as B-813's `:prefer_observed` gate, from the other side:
  that kept *observation* out of the hash, this keeps out a *desired*
  value whose consumer does not exist yet.
  """
  @spec self_naming_keys() :: [String.t()]
  def self_naming_keys, do: @self_naming_keys

  # B-317: the peer VictoriaLogs endpoint list is excluded from the hash too.
  #
  # Its address was wrong from the day the feature shipped (WireGuard IP + the
  # HTTP port, an address nothing listens on), so correcting it moves the
  # rendered env for 7 of the fleet's 8 projects at once. Every one of those
  # replicas would restart to receive a *read* endpoint — a value that changes
  # where the VM can go looking for logs, never whether it serves traffic.
  #
  # That trade is plainly bad: the wave is not serialized across projects (the
  # rolling gate holds replicas within a project, not projects against each
  # other), and doubled VMs during concurrent swaps have already caused a
  # host-global OOM that killed the ops_center VM (2026-06-22). Weigh that
  # against the benefit and the benefit is close to zero — the fan-out that
  # answers operator log queries is the one inside ops_center, and ops_center
  # gets the corrected value from `apply_version` when this fix deploys.
  #
  # The other projects pick it up on their next natural deploy. Nothing degrades
  # while they wait: their endpoints are exactly as broken as they have always
  # been, and no code path depends on them being right.
  @log_federation_keys ~w(VICTORIALOGS_REMOTE_ENDPOINTS)

  @doc """
  Platform-env keys `ConfigHash` drops before hashing.

  Each entry is a value that is genuinely emitted into the env file but whose
  arrival does not need to be *forced* — either nothing in the running image
  reads it yet (`self_naming_keys/0`), or it only widens where the VM may read
  from (`@log_federation_keys`). Folding those into `desired_config_hash` buys
  nothing and spends a fleet-wide restart wave.

  ## This list has a cost, and it is not zero

  An excluded key is invisible to drift detection: `desired_config_hash ==
  observed_config_hash` will read as converged while the running VM holds a
  stale value for it. That is acceptable only because each key here is
  inert-if-stale AND is rewritten by `apply_version`, so it self-corrects on the
  next deploy of that project.

  **Do not add a key here to avoid a restart you simply find inconvenient.** If
  a value must be live to be correct, it belongs in the hash and the wave is the
  price. The test suite asserts this list's exact contents so growing it is a
  deliberate act with a reviewer attached.
  """
  @spec hash_excluded_keys() :: [String.t()]
  def hash_excluded_keys, do: @self_naming_keys ++ @log_federation_keys

  @spec self_naming_map(String.t(), String.t()) :: %{optional(String.t()) => String.t()}
  defp self_naming_map(node_name, ip) when is_binary(node_name) and is_binary(ip) do
    with [prefix, _addr] <- String.split(node_name, "@", parts: 2),
         [a, b, c, _d] <- String.split(ip, ".") do
      %{"RELEASE_NODE_PREFIX" => prefix, "CLUSTER_ADDR_PREFIX" => "#{a}.#{b}.#{c}."}
    else
      _ -> %{}
    end
  end

  defp self_naming_map(_, _), do: %{}

  # Build CLUSTER_NODES from fc-bridge pool IPs. Returns :error if any
  # target server is missing a pool allocation for the project (the
  # actuator will then fall back to the project's static vm_ip and
  # clustering will not be configured — surfaces on /drift as a config
  # issue rather than silently producing nonsense).
  # ops_center is watchdog-managed at a static per-server IP (172.20.N.12).
  # Skip the NetworkPool lookup; derive CLUSTER_NODES from the static placement.
  defp wireguard_cluster_nodes(
         %{slug: "ops_center"} = _project,
         server_name,
         targets,
         node_release_name,
         _artifact_hash,
         _opts
       ) do
    result =
      Enum.reduce_while(targets, {:ok, %{}}, fn name, {:ok, acc} ->
        # ops_center runs at a static per-server placement (172.20.N.12),
        # not a NetworkPool-allocated IP — derive it from the server index.
        case Topology.ops_center_vm_ip(name) do
          nil -> {:halt, :error}
          ip -> {:cont, {:ok, Map.put(acc, name, ip)}}
        end
      end)

    case result do
      {:ok, addrs} ->
        own_ip = Map.get(addrs, server_name)

        if own_ip do
          nodes =
            Enum.map_join(targets, ",", fn n -> "#{node_release_name}@#{Map.fetch!(addrs, n)}" end)

          {:ok, nodes, own_ip}
        else
          :error
        end

      :error ->
        :error
    end
  end

  # B-813: same single-source-of-truth rule as the placement path — the caller's
  # `:own_ip` wins for THIS server, an already-running peer contributes the
  # address it actually holds, and only a not-yet-started peer is derived.
  #
  # B-1700: only THIS server's address is required. A peer whose address
  # cannot be resolved yet (a replica still being placed, no pool /28 on its
  # host) is left out of CLUSTER_NODES instead of wiping the whole cluster
  # map — 2026-10-03 that turned the running coding_agent node on server5 into
  # an unclustered `name@hostname` node while server7 was being added. The
  # peer joins on the next render once it has an address.
  defp wireguard_cluster_nodes(project, server_name, targets, node_release_name, artifact_hash, opts)
       when is_binary(artifact_hash) do
    addrs =
      Enum.flat_map(targets, fn name ->
        with {:ok, server} <- Server.by_name(name, authorize?: false),
             {:ok, ip} <-
               legacy_peer_ip(project, server, name, server_name, artifact_hash, opts) do
          [{name, ip}]
        else
          _ ->
            if name != server_name do
              Logger.warning(
                "EnvBuilder: #{project.slug} peer #{name} has no cluster address yet — left out of CLUSTER_NODES"
              )
            end

            []
        end
      end)

    case List.keyfind(addrs, server_name, 0) do
      {_, own_ip} ->
        nodes = Enum.map_join(addrs, ",", fn {_, ip} -> "#{node_release_name}@#{ip}" end)
        {:ok, nodes, own_ip}

      nil ->
        :error
    end
  end

  defp wireguard_cluster_nodes(_project, _server, _targets, _node, _hash, _opts), do: :error

  # Suffix the release name with the first 12 chars of the artifact hash
  # (matches `Fusebox.ControlPlane.vm_name/2`'s VM-naming scheme). Falls
  # back to the bare release name if no hash is supplied — preserves the
  # legacy behavior for any callsite that hasn't been updated.
  defp release_node_name(release_name, hash) when is_binary(hash) and byte_size(hash) >= 12 do
    "#{release_name}_#{String.slice(hash, 0, 12)}"
  end

  defp release_node_name(release_name, _), do: release_name

  defp heart_map(project) do
    release_name = project.release_name || project.slug
    release_bin = "/opt/app/bin/#{release_name}"

    # HEART_COMMAND is a space-separated string consumed by the BEAM heart
    # process. The serialized env file form quotes it; the in-VM bootstrap
    # path will set it via System.put_env unquoted (the OS env API takes
    # the raw value, no shell parsing).
    %{
      "HEART_COMMAND" => "#{release_bin} daemon",
      "HEART_BEAT_TIMEOUT" => heart_beat_timeout(project)
    }
  end

  # build_agent saturates its own CPU running `mix compile` for the projects it
  # builds. That starves the build_agent daemon BEAM's scheduler, so its heart
  # heartbeat misses the default 30s window and heart fires a FALSE restart — the
  # same self-inflicted starvation that already forced net_ticktime 60 → 120
  # (B-077). The false restart re-execs HEART_COMMAND with the daemon's inherited
  # ELIXIR_ERL_OPTIONS, which `rel/env.sh.eex` re-appends `-heart` to → duplicate
  # `-heart` → `init:get_argument(heart)` returns `{ok,[[],[]]}` → heart's
  # check_start_heart/0 case_clause crash → heart's clean kill-then-restart breaks
  # → stale daemons accumulate → OOM (2026-06-05 build-pipeline incident). A
  # generous timeout tolerates compile starvation; heart's genuine-crash recovery
  # still fires (and the reconciler recreates the VM as belt-and-suspenders).
  #
  # Other bursty, I/O-heavy nodes (bulk ingest, local index builds) starve the
  # 30s beat the same way; give them a longer window via their env profile
  # (`heart_beat_timeout:`). Steady-state web apps keep 30s.
  defp heart_beat_timeout(%{slug: "build_agent"}), do: "300"

  defp heart_beat_timeout(project) do
    case env_profile(project)[:heart_beat_timeout] do
      nil -> "30"
      secs -> to_string(secs)
    end
  end

  # B-178: server_index/cluster_ip_for/cluster_host_octet removed — the
  # overlay derivation is owned by OpsCenter.Topology (single writer, §4).

  # B-317: the WireGuard-IP helper that used to live here fed
  # `maybe_put_remote_vlogs/2`, which now uses the fc-bridge IP — the address
  # VictoriaLogs actually serves HTTP on. Nothing else needed a WG address, so
  # the helper is gone rather than left as a trap for the next caller to reach
  # for when they want "the peer's address".

  defp legacy_peer_ip(project, server, name, server_name, artifact_hash, opts) do
    own_ip = Keyword.get(opts, :own_ip)

    # See `placement_ip/5` — observed state must not reach ConfigHash.
    observed =
      if Keyword.get(opts, :prefer_observed, false) do
        observed_ip_at_version(project.id, server.id, "default", artifact_hash)
      end

    cond do
      name == server_name and is_binary(own_ip) -> {:ok, own_ip}
      is_binary(observed) -> {:ok, observed}
      true -> NetworkPool.resolve_ip(project.id, server.id, artifact_hash)
    end
  end
end

defmodule OpsCenter.Release.Bootstrap do
  @moduledoc """
  First-install commands for a release, where Mix is not available.

  Run them against the running control plane:

      bin/ops_center rpc 'OpsCenter.Release.Bootstrap.create_admin("you@example.org")'
      bin/ops_center rpc 'OpsCenter.Release.Bootstrap.register_server("server1", ip_address: "203.0.113.10")'

      bin/ops_center rpc 'OpsCenter.Release.Bootstrap.register_platform(version: "v1.1.1")'

  All are idempotent: re-running them during a bring-up changes nothing that
  is already right.
  """

  alias OpsCenter.Accounts.User
  alias OpsCenter.ControlPlane.NetworkPoolPlanner
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Topology

  require Ash.Query

  @doc """
  Creates (or promotes) an active platform admin.

  Without `password:` a random password is generated and returned once, so it
  can be printed to the operator's terminal; sign in and change it. An existing
  user keeps its password and is only approved and promoted (`nil` is returned
  in place of a password).
  """
  @spec create_admin(String.t(), keyword()) :: {:ok, User.t(), String.t() | nil}
  def create_admin(email, opts \\ []) when is_binary(email) do
    case find_user(email) do
      nil ->
        {password, generated} =
          case Keyword.get(opts, :password) do
            nil -> then(generated_password(), &{&1, &1})
            given -> {given, nil}
          end

        user =
          User
          |> Ash.Changeset.for_create(
            :register_with_password,
            %{email: email, password: password, password_confirmation: password},
            authorize?: false
          )
          |> Ash.create!()
          |> activate_admin()

        report("admin #{email} created")
        if generated, do: report("generated password (shown once): #{generated}")
        {:ok, user, generated}

      user ->
        user = activate_admin(user)
        report("admin #{email} already existed: approved and promoted, password unchanged")
        {:ok, user, nil}
    end
  end

  @doc """
  Registers a fleet host, or updates its address if it is already registered.
  A new host starts `:online`; an existing host keeps its status.

  The mesh (WireGuard) address comes from `OpsCenter.Topology` for the name.
  Options: `ip_address:` (required, the host's public address), `host_type:`
  (`:server` for a fusebox-backed compute host, the default; `:vm` for a host
  without fusebox such as a database voter), `hostname:`.
  """
  @spec register_server(String.t(), keyword()) :: {:ok, Server.t()} | {:error, term()}
  def register_server(name, opts) when is_binary(name) do
    attrs =
      %{
        name: name,
        hostname: Keyword.get(opts, :hostname, name),
        ip_address: Keyword.fetch!(opts, :ip_address),
        host_type: Keyword.get(opts, :host_type, :server),
        wireguard_ip: Topology.wireguard_ip(name)
      }

    result =
      case Server |> Ash.Query.filter(name == ^name) |> Ash.read_one(authorize?: false) do
        {:ok, nil} -> Server.create(Map.put(attrs, :status, :online), authorize?: false)
        {:ok, server} -> Server.update(server, attrs, authorize?: false)
        {:error, _} = error -> error
      end

    with {:ok, server} <- result do
      report("server #{name} registered (mesh #{server.wireguard_ip || "none"}, #{server.host_type})")

      {:ok, server}
    end
  end

  # The platform's own projects. The slugs are fixed: the control plane and the
  # host agent find these rows by slug.
  @platform_projects [
    {%{
       slug: "ops_center",
       name: "OpsCenter",
       database_name: "ops_center",
       release_name: "ops_center",
       release_module: "OpsCenter.Release",
       memory_mb: 3072,
       disk_size_mb: 1536,
       importance: :critical,
       health_check_strategy: :http
     }, "ops-center"},
    {%{
       slug: "build_agent",
       name: "Builder",
       stack: :otp,
       database_name: "none",
       release_name: "build_agent",
       port: 4001,
       memory_mb: 12_288,
       cpu_units: 4,
       disk_size_mb: 8192,
       rollout_strategy: :drain_when_idle,
       health_check_strategy: :heartbeat
     }, "ops-center-builder"},
    {%{
       slug: "fusebox",
       name: "Host agent",
       stack: :otp,
       database_name: "none",
       release_name: "fusebox",
       importance: :critical,
       deploy_strategy: :bare_metal,
       skip_env_regen: true,
       health_check_strategy: :heartbeat
     }, "ops-center-host"}
  ]

  @repo_base "https://github.com/kittyfromouterspace"

  @doc """
  Registers OpsCenter, the builder and the host agent as system projects (B-5043).

  This gives a fresh install something to bind secrets to and to track its own
  version with. It starts, stops and builds nothing: a new row gets a **paused**
  intent without servers or a version, and the reconciler ignores both until an
  operator adopts the project.

  Options:

    * `version:` (required) the release tag, such as `"v1.1.1"`. It is stored as
      the branch, so the GitHub poller does not follow `main`.
    * `repos:` source URLs by slug, for installs that build from their own
      mirror, such as `%{"ops_center" => "https://git.example.org/ops-center.git"}`.

  For a project that already exists, the first run only marks it as a system
  project. Pass `repoint: true` to also change its repo and version.
  """
  @spec register_platform(keyword()) :: {:ok, [Project.t()]} | {:error, term()}
  def register_platform(opts) do
    version = Keyword.fetch!(opts, :version)
    repos = Keyword.get(opts, :repos, %{})
    repoint? = Keyword.get(opts, :repoint, false)

    if version =~ ~r/\Av\d+\.\d+\.\d+\z/ do
      OpsCenter.Repo.transaction(fn ->
        Enum.map(@platform_projects, fn {attrs, repo} ->
          source = %{
            repo: Map.get(repos, attrs.slug, "#{@repo_base}/#{repo}.git"),
            branch: version
          }

          case register_platform_project(attrs, source, repoint?) do
            {:ok, project} -> project
            {:error, reason} -> OpsCenter.Repo.rollback(reason)
          end
        end)
      end)
    else
      {:error, "version must be a release tag such as v1.1.1, got: #{inspect(version)}"}
    end
  end

  defp register_platform_project(attrs, source, repoint?) do
    case Project |> Ash.Query.filter(slug == ^attrs.slug) |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        create_platform_project(attrs, source)

      {:ok, project} ->
        with {:ok, project} <- adopt(project, if(repoint?, do: source, else: %{})) do
          report("project #{project.slug} is a system project (#{project.repo} @ #{project.branch})")

          {:ok, project}
        end

      {:error, _} = error ->
        error
    end
  end

  defp create_platform_project(attrs, source) do
    attrs =
      attrs
      |> Map.merge(source)
      |> Map.merge(%{
        domain: "#{String.replace(attrs.slug, "_", "-")}.internal",
        audience: :internal,
        target_servers: []
      })

    # target_servers is explicit because the column's own default is a host name.
    with {:ok, project} <- Project.create(attrs, authorize?: false),
         {:ok, project} <- adopt(project, %{}),
         {:ok, _intent} <-
           ProjectIntent
           |> Ash.Changeset.for_create(
             :create,
             %{project_id: project.id, paused: true, version_pinned: true, replica_servers: []},
             authorize?: false
           )
           |> Ash.create() do
      report("project #{project.slug} registered, paused (#{project.repo} @ #{project.branch})")
      {:ok, project}
    end
  end

  defp adopt(project, source) do
    project
    |> Ash.Changeset.for_update(:adopt_as_system, source, authorize?: false)
    |> Ash.update()
  end

  @doc """
  Adopts the first builder: records a release that was built outside the normal
  pipeline and lets the reconciler start it (B-5043).

  `playbooks/bootstrap-builder.yml` calls this once the artifact and the
  builder's base image are on the host. Options, all required:

    * `server:` the host the builder runs on
    * `artifact_hash:` sha256 of the release tarball in the artifact store
    * `source_ref:` the commit it was built from

  The only credential the builder needs is the host agent's cookie. OpsCenter
  already has it, so it goes from this node into the secret store and is
  delivered in the sealed boot bundle. Build API access is a grant that the
  control plane issues itself.

  Refuses to replace a builder that already has a version, because updates go
  through the pipeline. `replace: true` overrides that, for a builder that can
  no longer build its own successor.
  """
  @spec adopt_builder(keyword()) :: {:ok, Project.t()} | {:error, term()}
  def adopt_builder(opts) do
    server = Keyword.fetch!(opts, :server)
    hash = Keyword.fetch!(opts, :artifact_hash)
    ref = Keyword.fetch!(opts, :source_ref)

    with :ok <- check(hash =~ ~r/\A[0-9a-f]{64}\z/, "artifact_hash must be a sha256"),
         :ok <- check(ref =~ ~r/\A[0-9a-f]{40}\z/, "source_ref must be a full commit id"),
         {:ok, cookie} <- host_agent_cookie(),
         {:ok, %{}} <- find_server(server),
         {:ok, %{system: true} = project} <- find_platform_project("build_agent"),
         {:ok, intent} <- ProjectIntent.for_project(project.id, authorize?: false),
         :ok <-
           check(
             intent.desired_version in [nil, hash] or Keyword.get(opts, :replace, false),
             "the builder already runs a version (replace: true overrides)"
           ),
         :ok <-
           Secret.set_secret("build_agent", "release_cookie", cookie, "Host agent cookie", authorize?: false),
         :ok <- bind_builder_cookie(),
         {:ok, project} <- configure_builder(project, server),
         {:ok, _pools} <- NetworkPoolPlanner.reconcile_all(),
         {:ok, intent} <-
           update_intent(intent, %{desired_source_ref: ref, replica_servers: [server]}),
         {:ok, _artifact} <- record_artifact(project, server, hash, ref),
         {:ok, _intent} <-
           update_intent(intent, %{desired_version: hash, source_ref: ref, paused: false}) do
      report("project build_agent adopted on #{server} (#{String.slice(hash, 0, 12)})")
      {:ok, project}
    end
  end

  @doc """
  Hand the host agents to the reconciler.

  Options, both required:

    * `servers:` the hosts that run the host agent
    * `artifact_hash:` a ready fusebox release the install's own builder made

  Unlike the builder, the host agent is never adopted from a hand-built release:
  the reconciler deploys it to every listed host, so it must come out of the
  pipeline. The hosts need the musl runtime libraries in /lib/x86_64-linux-musl
  (the `fusebox` role with `fusebox_release_libc: musl` copies them), because the
  builder links against musl. Check that the release starts on a host before
  calling this (see the host-agent runbook).

  Refuses a different version once one is set: later updates go through the
  pipeline and a re-pin.
  """
  @spec adopt_host_agent(keyword()) :: {:ok, Project.t()} | {:error, term()}
  def adopt_host_agent(opts) do
    servers = Keyword.fetch!(opts, :servers)
    hash = Keyword.fetch!(opts, :artifact_hash)

    with :ok <- check(servers != [], "servers must name at least one host"),
         :ok <- check(hash =~ ~r/\A[0-9a-f]{64}\z/, "artifact_hash must be a sha256"),
         :ok <- find_servers(servers),
         {:ok, %{system: true} = project} <- find_platform_project("fusebox"),
         {:ok, artifact} <- ready_build(project, hash),
         {:ok, intent} <- ProjectIntent.for_project(project.id, authorize?: false),
         :ok <-
           check(
             intent.desired_version in [nil, hash],
             "the host agent already has a version: update it through the pipeline"
           ),
         {:ok, project} <- Project.update(project, %{target_servers: servers}, authorize?: false),
         {:ok, _intent} <-
           update_intent(intent, %{
             replica_servers: servers,
             desired_version: hash,
             desired_source_ref: artifact.source_ref,
             source_ref: artifact.source_ref,
             paused: false
           }) do
      report("project fusebox adopted on #{Enum.join(servers, ", ")} (#{String.slice(hash, 0, 12)})")

      {:ok, project}
    end
  end

  defp find_servers(names) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case find_server(name) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp ready_build(project, hash) do
    case BuildArtifact
         |> Ash.Query.filter(project_id == ^project.id and artifact_hash == ^hash and status == :ready)
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        {:error, "no ready fusebox build #{String.slice(hash, 0, 12)} from the pipeline"}

      other ->
        other
    end
  end

  defp check(true, _message), do: :ok
  defp check(false, message), do: {:error, message}

  defp host_agent_cookie do
    case :ops_center
         |> Application.get_env(FirecrackerManager, [])
         |> Keyword.get(:fusebox_cookie) do
      cookie when is_binary(cookie) and cookie != "" -> {:ok, cookie}
      _ -> {:error, "this node has no FUSEBOX_COOKIE"}
    end
  end

  defp find_server(name) do
    case Server |> Ash.Query.filter(name == ^name) |> Ash.read_one(authorize?: false) do
      {:ok, nil} -> {:error, "server #{name} is not registered"}
      other -> other
    end
  end

  defp find_platform_project(slug) do
    case Project
         |> Ash.Query.filter(slug == ^slug and system == true)
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} -> {:error, "run register_platform first: no system project #{slug}"}
      other -> other
    end
  end

  defp bind_builder_cookie do
    case ContainerBinding
         |> Ash.Query.filter(project_slug == "build_agent" and env_var_name == "RELEASE_COOKIE")
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        with {:ok, _} <-
               ContainerBinding.create_binding(
                 %{
                   project_slug: "build_agent",
                   env_var_name: "RELEASE_COOKIE",
                   secret_service: "build_agent",
                   secret_key: "release_cookie",
                   via: :bundle,
                   description: "Lets the builder reach the host agent"
                 },
                 authorize?: false
               ),
             do: :ok

      {:ok, _} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp configure_builder(project, server) do
    config =
      project.config
      |> Kernel.||(%{})
      |> Map.merge(OpsCenter.Release.build_agent_config(server))
      |> Map.put("BUILD_WORKER", "enabled")

    attrs =
      Map.merge(OpsCenter.Release.build_agent_resource_spec(), %{
        config: config,
        target_servers: [server]
      })

    Project.update(project, attrs, authorize?: false)
  end

  defp record_artifact(project, server, hash, ref) do
    case BuildArtifact
         |> Ash.Query.filter(project_id == ^project.id and artifact_hash == ^hash)
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            artifact_kind: :tarball,
            source_ref: ref,
            source_branch: project.branch,
            present_on_servers: [server],
            status: :ready
          },
          authorize?: false
        )
        |> Ash.create()

      other ->
        other
    end
  end

  defp update_intent(intent, attrs) do
    intent |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()
  end

  defp find_user(email) do
    User |> Ash.Query.filter(email == ^email) |> Ash.read_one!(authorize?: false)
  end

  defp activate_admin(user) do
    user
    |> Ash.Changeset.for_update(:approve_user, %{}, authorize?: false)
    |> Ash.update!()
    |> Ash.Changeset.for_update(:set_role, %{platform_role: :admin}, authorize?: false)
    |> Ash.update!()
  end

  defp generated_password, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp report(line), do: IO.puts(line)
end

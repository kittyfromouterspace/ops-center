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
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Server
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

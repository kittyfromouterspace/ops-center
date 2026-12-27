defmodule OpsCenter.Factory do
  @moduledoc """
  Test factory for creating Ash resources.

  Provides `build/2` for generating attribute maps and `create!/2` for
  persisting records through Ash with authorization disabled.
  """

  # ---------------------------------------------------------------------------
  # Build helpers -- return plain maps suitable for Ash action params
  # ---------------------------------------------------------------------------

  alias OpsCenter.Domain.Project
  alias OpsCenter.Planning.BacklogItem

  def build(type, attrs \\ %{})

  def build(:user, attrs) do
    n = System.unique_integer([:positive])

    default = %{
      email: "user#{n}@test.com",
      password: "Password123!",
      password_confirmation: "Password123!"
    }

    Map.merge(default, Map.new(attrs))
  end

  def build(:admin, attrs) do
    build(
      :user,
      Map.merge(%{email: "admin#{System.unique_integer([:positive])}@test.com"}, Map.new(attrs))
    )
  end

  def build(:project, attrs) do
    slug = "project-#{System.unique_integer([:positive])}"

    default = %{
      name: "Test Project #{slug}",
      slug: slug,
      repo: "git@github.com:test/#{slug}.git",
      domain: "#{slug}.test.com",
      database_name: "#{slug}_db",
      status: :stopped,
      deploy_strategy: :self_deploy
    }

    Map.merge(default, Map.new(attrs))
  end

  def build(:campaign, attrs) do
    n = System.unique_integer([:positive])

    default = %{
      slug: "campaign-#{n}",
      name: "Test campaign #{n}",
      hypothesis: "More useful content increases blog-attributed signups",
      project_slug: "example_app",
      primary_metric_key: "blog_signups",
      stage: :draft,
      mode: :off
    }

    Map.merge(default, Map.new(attrs))
  end

  def build(:server, attrs) do
    n = System.unique_integer([:positive])

    default = %{
      name: "server-#{n}",
      hostname: "server-#{n}",
      ip_address: "10.0.0.#{rem(abs(n), 254) + 1}",
      wireguard_ip: "10.80.#{rem(abs(n), 254) + 1}.1",
      status: :online,
      role: :primary,
      cpu_count: 4,
      memory_gb: 8,
      disk_gb: 100
    }

    Map.merge(default, Map.new(attrs))
  end

  def build(:deployment, attrs) do
    default = %{
      version: "#{System.unique_integer([:positive, :monotonic])}",
      status: :pending,
      strategy: :rolling,
      triggered_by: "test"
    }

    Map.merge(default, Map.new(attrs))
  end

  # ---------------------------------------------------------------------------
  # Create helpers -- persist through Ash actions
  # ---------------------------------------------------------------------------
  def build(:server_network_pool, attrs) do
    default = %{
      base_ip: "172.20.1.8",
      prefix_len: 29,
      pool_size: 6
    }

    Map.merge(default, Map.new(attrs))
  end

  @doc """
  Create a resource record via Ash, bypassing authorization.

  For `:user` and `:admin`, the `register_with_password` action is used so
  that AshAuthentication hashes the password and generates a token.
  The user is then promoted to `:active` status via the `approve_user`
  action (registration defaults to `:pending`).
  """
  def create!(resource_type, attrs \\ %{})

  def create!(:user, attrs) do
    attrs = Map.new(attrs)
    # :platform_role and :status are applied by the post-registration steps
    # below; register_with_password only accepts email + password, so strip
    # them from the create params. B-2831: ssh_host_admin/github_username are
    # applied via the :set_host_admin action for the same reason.
    params =
      :user
      |> build(attrs)
      |> Map.drop([:platform_role, :status, :github_username, :ssh_host_admin, :agent_principal])

    user =
      OpsCenter.Accounts.User
      |> Ash.Changeset.for_create(:register_with_password, params, authorize?: false)
      |> Ash.create!()

    # Activate user (registration defaults to :pending status)
    user =
      if Map.get(attrs, :status, :active) == :active do
        user
        |> Ash.Changeset.for_update(:approve_user, %{}, authorize?: false)
        |> Ash.update!()
      else
        user
      end

    # Set role if specified (defaults to :user from the resource). B-5398:
    # :mission_user was silently ignored here, so such users were :user.
    user =
      case Map.get(attrs, :platform_role) do
        role when role in [:admin, :user, :mission_user] ->
          user
          |> Ash.Changeset.for_update(:set_role, %{platform_role: role}, authorize?: false)
          |> Ash.update!()

        _ ->
          user
      end

    # B-2831: host-admin membership via its own action (validates that a host
    # admin carries a github_username to provision from).
    user =
      if Map.get(attrs, :ssh_host_admin) == true do
        user
        |> Ash.Changeset.for_update(
          :set_host_admin,
          %{ssh_host_admin: true, github_username: Map.get(attrs, :github_username)},
          authorize?: false
        )
        |> Ash.update!()
      else
        user
      end

    # B-4845: agent-principal flag via its own admin action.
    user =
      if Map.get(attrs, :agent_principal) == true do
        user
        |> Ash.Changeset.for_update(:set_agent_principal, %{agent_principal: true}, authorize?: false)
        |> Ash.update!()
      else
        user
      end

    user
  end

  def create!(:admin, attrs) do
    create!(:user, Map.merge(%{platform_role: :admin}, Map.new(attrs)))
  end

  @doc """
  B-5431: a ticket fixture. `BacklogItem.create/2` with the same arguments,
  for a test that does not care about the mission.

  With `project_slugs` it is a plain create. Without, the ticket ends up with
  no mission, like a ticket filed before a mission became required: it is
  created under a fixture mission and the link is removed again.
  """
  def create_ticket(attrs, opts \\ []) do
    attrs = Map.new(attrs)

    if Enum.any?(List.wrap(attrs[:project_slugs]), &(&1 not in [nil, ""])) do
      BacklogItem.create(attrs, opts)
    else
      slug = fixture_mission_slug()

      with {:ok, item} <-
             BacklogItem.create(Map.put(attrs, :project_slugs, [slug]), opts) do
        import Ecto.Query, only: [from: 2]

        OpsCenter.Repo.delete_all(from(l in OpsCenter.Planning.BacklogItemProject, where: l.backlog_item_id == ^item.id))

        {:ok, item}
      end
    end
  end

  @doc "`create_ticket/2`, raising on an error."
  def create_ticket!(attrs, opts \\ []) do
    case create_ticket(attrs, opts) do
      {:ok, item} -> item
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  # A slug of its own per ticket: one shared slug would make concurrent
  # tests wait on each other's unique-index lock.
  defp fixture_mission_slug do
    create!(:project, %{slug: "fixture-mission-#{System.unique_integer([:positive])}"}).slug
  end

  def create!(:project, attrs) do
    params = build(:project, attrs)

    Project
    |> Ash.Changeset.for_create(:create, params, authorize?: false)
    |> Ash.create!()
  end

  def create!(:server, attrs) do
    params = build(:server, attrs)

    OpsCenter.Domain.Server
    |> Ash.Changeset.for_create(:create, params, authorize?: false)
    |> Ash.create!()
  end

  def create!(:deployment, attrs) do
    params = build(:deployment, attrs)

    OpsCenter.Domain.Deployment
    |> Ash.Changeset.for_create(:create, params, authorize?: false)
    |> Ash.create!()
  end

  def create!(:server_network_pool, attrs) do
    params = build(:server_network_pool, attrs)

    OpsCenter.Domain.ServerNetworkPool
    |> Ash.Changeset.for_create(:create, params, authorize?: false)
    |> Ash.create!()
  end

  # An open alert to point a proposal at: since B-2457 an alert_id must name a
  # real, unresolved row when the proposal is authored.
  def create!(:alert, attrs) do
    Ash.Seed.seed!(
      OpsCenter.Domain.Alert,
      Map.merge(
        %{
          service_name: "svc-#{System.unique_integer([:positive])}",
          alert_type: :dep_vulnerable,
          severity: :warning,
          status: :active,
          message: "test"
        },
        Map.new(attrs)
      )
    )
  end

  @doc "A replica of `project` on `server` as its last heartbeat reported it (`replica_states`)."
  def heartbeat!(project, server, attrs \\ %{}) do
    default = %{
      project_id: project.id,
      server_id: server.id,
      vm_name: "#{project.slug}-vm",
      health: :ok,
      last_heartbeat_at: DateTime.utc_now()
    }

    OpsCenter.Domain.ReplicaState
    |> Ash.Changeset.for_create(:record_heartbeat, Map.merge(default, Map.new(attrs)), authorize?: false)
    |> Ash.create!()
  end
end

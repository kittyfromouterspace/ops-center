defmodule OpsCenter.TenantIsolationTest do
  @moduledoc """
  B-4846: a member of project A must not reach project B's memory, logs or
  operator-only project fields, and only fleet operators see host-level data.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.User
  alias OpsCenter.Agent.MemoryEntry
  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Domain.Server
  alias OpsCenter.Factory

  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.delete_env(:ops_center, :user_role_scope)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    a = Factory.create!(:project, %{slug: "tenant-a-#{System.unique_integer([:positive])}"})
    b = Factory.create!(:project, %{slug: "tenant-b-#{System.unique_integer([:positive])}"})

    member = Factory.create!(:user, %{platform_role: :mission_user})
    staff = Factory.create!(:user)
    owner = Factory.create!(:user)

    for {u, role} <- [{member, :member}, {staff, :member}, {owner, :owner}] do
      ProjectMembership.add_member!(%{project_id: a.id, user_id: u.id, role: role},
        authorize?: false
      )
    end

    %{a: a, b: b, member: member, staff: staff, owner: owner}
  end

  defp run(resource, action, args, actor) do
    resource
    |> Ash.ActionInput.for_action(action, args)
    |> Ash.run_action(actor: actor)
  end

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_), do: false

  describe "memory" do
    test "a member cannot search or write another project's memory", %{b: b, member: m} do
      assert forbidden?(run(MemoryEntry, :search, %{project: b.slug, query: "x"}, m))
      assert forbidden?(run(MemoryEntry, :remember, %{project: b.slug, content: "x"}, m))
      assert forbidden?(run(MemoryEntry, :stage, %{project: b.slug, content: "x"}, m))
    end

    test "a member cannot read a group pool or write the shared pools", %{member: m} do
      assert forbidden?(run(MemoryEntry, :search, %{project: "group:any", query: "x"}, m))

      for pool <- ["ops", "shared", "group:any"] do
        assert forbidden?(run(MemoryEntry, :remember, %{project: pool, content: "x"}, m))
      end
    end

    test "a member reaches its own project's memory", %{a: a, member: m} do
      refute forbidden?(run(MemoryEntry, :search, %{project: a.slug, query: "x"}, m))
    end

    test "an agent principal may write the shared pools" do
      agent = Factory.create!(:user, %{agent_principal: true})

      refute forbidden?(run(MemoryEntry, :stage, %{project: "ops", content: "a plain note"}, agent))
    end
  end

  describe "fleet status" do
    test "host-level tools are fleet-operator only", %{member: m, staff: s} do
      for actor <- [m, s],
          action <- [:haproxy_backends, :running_vms, :log_sources, :cluster_status] do
        assert forbidden?(run(FleetStatus, action, %{}, actor)), "#{action} reachable"
      end

      assert forbidden?(run(FleetStatus, :logs, %{server: "server4"}, m))
      assert forbidden?(run(FleetStatus, :logs, %{unit: "sshd"}, m))
    end

    test "project logs are membership-checked", %{a: a, b: b, member: m} do
      assert forbidden?(run(FleetStatus, :vm_logs, %{project: b.slug}, m))
      assert forbidden?(run(FleetStatus, :logs, %{project: b.slug}, m))
      refute forbidden?(run(FleetStatus, :vm_logs, %{project: a.slug}, m))
    end

    test "a tenant's LogsQL filter cannot escape its project", %{a: a, member: m} do
      assert forbidden?(run(FleetStatus, :logs, %{project: a.slug, filter: "x) OR (service:other"}, m))

      assert forbidden?(run(FleetStatus, :vm_logs, %{project: a.slug, filter: "x | stats count()"}, m))
    end

    # B-64: `environment` picks the other member of a pair; a member of the
    # test project must not read the live twin's logs through it.
    test "environment cannot reach a pair member the actor can't access", %{a: a, b: b, member: m} do
      {:ok, _} = OpsCenter.Environments.link(a.slug, b.slug)

      assert forbidden?(run(FleetStatus, :vm_logs, %{project: a.slug, environment: "live"}, m))
      assert forbidden?(run(FleetStatus, :logs, %{project: a.slug, environment: "live"}, m))
      assert forbidden?(run(FleetStatus, :logs, %{environment: "test"}, m))
      refute forbidden?(run(FleetStatus, :vm_logs, %{project: a.slug, environment: "test"}, m))
    end
  end

  describe "fleet summaries" do
    alias OpsCenter.Domain.ProjectIntent
    alias OpsCenter.Domain.ReplicaState

    setup %{a: a, b: b} do
      server = Factory.create!(:server, %{name: "sum-#{System.unique_integer([:positive])}"})

      for p <- [a, b] do
        Ash.Seed.seed!(ProjectIntent, %{project_id: p.id, desired_version: "v1aaaaaaaaaa"})

        Ash.Seed.seed!(ReplicaState, %{
          project_id: p.id,
          server_id: server.id,
          placement_name: "default",
          observed_version: "v1aaaaaaaaaa",
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        })
      end

      :ok
    end

    defp slugs({:ok, rows}), do: rows |> Enum.map(& &1["project"]) |> Enum.uniq() |> Enum.sort()

    test "a member sees only its projects in live_vms and deploy_status", %{
      a: a,
      member: m,
      staff: s
    } do
      for actor <- [m, s], action <- [:live_vms, :deploy_status] do
        assert slugs(run(FleetStatus, action, %{}, actor)) == [a.slug], "#{action} leaked"
      end
    end

    test "a fleet operator sees every project", %{a: a, b: b} do
      admin = Factory.create!(:admin)
      got = slugs(run(FleetStatus, :live_vms, %{}, admin))
      assert a.slug in got and b.slug in got
    end

    test "active_builds is scoped to member projects", %{b: b, member: m} do
      {:ok, rows} = run(FleetStatus, :active_builds, %{}, m)
      refute Enum.any?(rows, &(&1["project"] == b.slug))
    end

    test "per-project reports need project access", %{a: a, b: b, member: m} do
      assert forbidden?(run(FleetStatus, :step_timing_stats, %{project: b.slug}, m))
      assert forbidden?(run(FleetStatus, :change_failure_rate, %{project: b.slug}, m))
      assert forbidden?(run(FleetStatus, :change_failure_rate, %{}, m))
      refute forbidden?(run(FleetStatus, :step_timing_stats, %{project: a.slug}, m))
      refute forbidden?(run(FleetStatus, :change_failure_rate, %{project: a.slug}, m))
    end
  end

  describe "project-bound resources" do
    test "a :user reads other users, servers and incidents only as a fleet operator", %{staff: s} do
      other = Factory.create!(:user)
      Factory.create!(:server, %{name: "iso-#{System.unique_integer([:positive])}"})

      {:ok, users} = Ash.read(User, actor: s)
      assert Enum.map(users, & &1.id) == [s.id]
      assert {:ok, []} = Ash.read(Server, actor: s)

      Application.put_env(:ops_center, :user_role_scope, :fleet)
      {:ok, users} = Ash.read(User, actor: s)
      assert other.id in Enum.map(users, & &1.id)
      assert {:ok, [_ | _]} = Ash.read(Server, actor: s)
    end
  end

  describe "project" do
    test "a :user sees only its member projects by default", %{a: a, b: b, staff: s} do
      ids = [actor: s] |> Project.list!() |> Enum.map(& &1.id)
      assert a.id in ids
      refute b.id in ids
    end

    test "USER_ROLE_SCOPE=fleet restores the operator view for :user", %{b: b, staff: s} do
      Application.put_env(:ops_center, :user_role_scope, :fleet)
      assert b.id in ([actor: s] |> Project.list!() |> Enum.map(& &1.id))
    end

    test "release_cookie is hidden from non-admins", %{a: a, owner: o} do
      {:ok, p} = Project.get(a.id, actor: o)
      assert %Ash.ForbiddenField{} = p.release_cookie
    end

    test "an owner cannot change operator-only fields", %{a: a, owner: o} do
      {:ok, p} = Project.get(a.id, actor: o)

      for {field, value} <- [
            network_id: 4242,
            artifact_source_slug: "someone-else",
            target_servers: ["serverX"],
            release_cookie: "chosen-by-owner",
            config: %{"X" => "1"},
            mission_group: "other"
          ] do
        assert match?({:error, _}, Project.update(p, %{field => value}, actor: o)),
               "#{field} accepted"
      end

      assert {:ok, _} = Project.update(p, %{name: "Renamed"}, actor: o)
    end
  end
end

defmodule OpsCenterWeb.ApiSocket.SurfaceNotifierTest do
  @moduledoc """
  B-3024: `SurfaceNotifier` turns Broadcaster events into `changed` pushes on
  joined operator sockets, coalesces bursts, and scopes approvals to the
  admin + project-member audience.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.ChannelTest

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Notifications.Audience
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.ApiSocket
  alias OpsCenterWeb.ApiSocket.SurfaceNotifier
  alias Phoenix.Socket.Message

  @endpoint OpsCenterWeb.Endpoint

  setup do
    restart_notifier()
    :ok
  end

  # The notifier is a node-wide singleton. Restart it between tests so a
  # coalescing window from a previous test cannot swallow this test's
  # leading edge.
  defp restart_notifier do
    :ok = Supervisor.terminate_child(OpsCenter.Supervisor, SurfaceNotifier)
    {:ok, _pid} = Supervisor.restart_child(OpsCenter.Supervisor, SurfaceNotifier)
  end

  defp api_key(user) do
    key = ApiKey.create!(user.id, %{label: "b3024-test"}, authorize?: false)
    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  defp join_operator(user) do
    {:ok, socket} =
      Phoenix.ChannelTest.connect(ApiSocket, %{"token" => api_key(user)},
        connect_info: %{peer_data: %{address: {127, 0, 0, 1}}}
      )

    assert {:ok, _reply, _channel} = subscribe_and_join(socket, "operator:#{user.id}", %{})
    :ok
  end

  defp drain_changes(acc \\ []) do
    receive do
      %Message{event: "changed", payload: payload} -> drain_changes([payload | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp assert_changed_for(user) do
    topic = "operator:#{user.id}"

    assert_receive %Message{
                     topic: ^topic,
                     event: "changed",
                     payload: %{surface: "approvals", at: _}
                   },
                   1_000
  end

  defp refute_changed_for(user) do
    topic = "operator:#{user.id}"

    refute_receive %Message{
                     topic: ^topic,
                     event: "changed",
                     payload: %{surface: "approvals"}
                   },
                   200
  end

  describe "fleet surfaces" do
    test "a replicas broadcast invalidates drift, mission_control and pulse" do
      user = Factory.create!(:user)
      join_operator(user)

      Broadcaster.broadcast(:replicas, %{event: :test})

      assert drain_changes() |> Enum.map(& &1.surface) |> Enum.sort() ==
               ["drift", "mission_control", "pulse"]
    end

    test "a burst of 20 replica updates in 1s emits at most 2 per surface" do
      user = Factory.create!(:user)
      join_operator(user)

      for n <- 1..20 do
        Broadcaster.broadcast(:replicas, %{event: :test, n: n})
        Process.sleep(10)
      end

      # The trailing edge fires ~2s after the leading edge (first broadcast).
      Process.sleep(2_100)

      counts = drain_changes() |> Enum.map(& &1.surface) |> Enum.frequencies()

      assert counts["drift"] in [1, 2]
      assert counts["mission_control"] in [1, 2]
      assert counts["pulse"] in [1, 2]
    end

    test "an incidents broadcast invalidates only the incidents surface" do
      user = Factory.create!(:user)
      join_operator(user)

      Broadcaster.broadcast(:incidents, %{incident_id: "i"})

      assert Enum.map(drain_changes(), & &1.surface) == ["incidents"]
    end

    test "the incident draft write path broadcasts on :incidents" do
      alert = Factory.create!(:alert, %{})
      alert_id = alert.id
      Broadcaster.subscribe(:incidents)

      assert {:ok, incident} =
               OpsCenter.Jobs.IncidentDraftWorker.perform(%{args: %{"alert_id" => alert_id}})

      assert_receive {:incidents, %{incident_id: incident_id, alert_id: ^alert_id}}
                     when incident_id == incident.id
    end
  end

  describe "approvals audience" do
    test "an approval for project X reaches admins and members of X, not outsiders" do
      project = Factory.create!(:project)
      admin = Factory.create!(:admin)
      member = Factory.create!(:user)
      outsider = Factory.create!(:user)

      ProjectMembership.add_member!(
        %{project_id: project.id, user_id: member.id, role: :member},
        authorize?: false
      )

      join_operator(admin)
      join_operator(member)
      join_operator(outsider)

      Audience.broadcast_approval(project.id, proposal_id: "proposal-1", reason: :created)

      assert_changed_for(admin)
      assert_changed_for(member)
      refute_changed_for(outsider)
    end

    test "creating and deciding a real proposal both emit approvals to the same audience" do
      project = Factory.create!(:project)
      admin = Factory.create!(:admin)
      member = Factory.create!(:user)
      outsider = Factory.create!(:user)

      ProjectMembership.add_member!(
        %{project_id: project.id, user_id: member.id, role: :member},
        authorize?: false
      )

      join_operator(admin)
      join_operator(member)
      join_operator(outsider)

      {:ok, proposal} =
        Proposals.create(
          %{
            trigger_type: "manual",
            scope_key: "project:#{project.slug}",
            proposed_action: "Acknowledge an alert.",
            tool_name: "acknowledge_alert"
          },
          # B-4845: the approver must not be the author.
          Factory.create!(:admin)
        )

      assert proposal.status == :awaiting_approval
      assert_changed_for(admin)
      assert_changed_for(member)
      refute_changed_for(outsider)

      # Clear the coalescing window so the decision is a fresh leading edge.
      restart_notifier()

      {:ok, _approved} = Proposals.approve(proposal, "confirmed by operator", admin)

      assert_changed_for(admin)
      assert_changed_for(member)
      refute_changed_for(outsider)
    end

    test "a project-scoped approval does not include a viewer of that project" do
      project = Factory.create!(:project)
      admin = Factory.create!(:admin)
      viewer = Factory.create!(:user)

      ProjectMembership.add_member!(
        %{project_id: project.id, user_id: viewer.id, role: :viewer},
        authorize?: false
      )

      join_operator(admin)
      join_operator(viewer)

      Audience.broadcast_approval(project.id, reason: :created)

      assert_changed_for(admin)
      refute_changed_for(viewer)
    end
  end
end

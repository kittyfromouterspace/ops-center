defmodule OpsCenter.Agent.ImageRebuildAutoTest do
  @moduledoc """
  B-1599: rebuild_guest_image approved by policy for a stale-image alert on a
  project with live replicas on two servers; single-homed stays human.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.ImageRebuildAuto
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Factory
  alias OpsCenter.Repo

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)

    prior = Application.get_env(:ops_center, :agent_auto_approve)
    on_exit(fn -> Application.put_env(:ops_center, :agent_auto_approve, prior || []) end)
    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])

    %{agent: Factory.create!(:user, %{agent_principal: true})}
  end

  # A project with one replica per listed health, each on its own server
  # unless `same_server: true`, plus an open guest_image_stale alert unless
  # `stale: false`.
  defp project(healths, opts \\ []) do
    project = Factory.create!(:project, %{slug: "rb-#{System.unique_integer([:positive])}"})
    shared = Factory.create!(:server, %{})

    Enum.each(healths, fn health ->
      server = if opts[:same_server], do: shared, else: Factory.create!(:server, %{})
      insert_replica(project.id, server.id, health)
    end)

    if Keyword.get(opts, :stale, true), do: stale_alert(project.slug)
    project.slug
  end

  defp insert_replica(project_id, server_id, health) do
    {:ok, pid} = Ecto.UUID.dump(project_id)
    {:ok, sid} = Ecto.UUID.dump(server_id)

    Repo.query!(
      """
      INSERT INTO replica_states
        (id, project_id, server_id, placement_name, vm_name, health, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, $2, $3, $3, $4,
              (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
      """,
      # One row per (project, server, placement), so each replica gets its own
      # placement: two on one server are two placements, as in prod.
      [pid, sid, "p-#{System.unique_integer([:positive])}", health]
    )
  end

  defp stale_alert(slug) do
    Alert.upsert_for_service!(
      %{
        service_name: "server4/#{slug}",
        alert_type: :guest_image_stale,
        severity: :warning,
        status: :active,
        message: "guest image 15 days old",
        metadata: %{}
      },
      authorize?: false
    )
  end

  defp args(slug), do: %{"project" => slug}

  describe "eligible?/2" do
    test "a stale image on a project with live replicas on two servers is eligible" do
      slug = project(["ok", "ok"])
      assert ImageRebuildAuto.live_server_count(slug) == 2
      assert ImageRebuildAuto.eligible?("rebuild_guest_image", args(slug))
    end

    test "degraded and divergent replicas still serve, so they count" do
      assert ImageRebuildAuto.eligible?(
               "rebuild_guest_image",
               args(project(["degraded", "divergent"]))
             )
    end

    test "a single-homed project stays with a human" do
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", args(project(["ok"])))
    end

    test "two replicas on ONE server are still single-homed" do
      slug = project(["ok", "ok"], same_server: true)
      assert ImageRebuildAuto.live_server_count(slug) == 1
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", args(slug))
    end

    test "a down or unknown second replica does not count: nothing would serve through the swap" do
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", args(project(["ok", "down"])))
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", args(project(["ok", "unknown"])))
    end

    test "no open guest_image_stale alert is not eligible" do
      refute ImageRebuildAuto.eligible?(
               "rebuild_guest_image",
               args(project(["ok", "ok"], stale: false))
             )
    end

    test "another tool, an unknown project, or missing args is not eligible" do
      slug = project(["ok", "ok"])
      refute ImageRebuildAuto.eligible?("recycle_vm", args(slug))
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", args("no-such-project"))
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", %{"project" => ""})
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", %{})
      refute ImageRebuildAuto.eligible?("rebuild_guest_image", nil)
    end
  end

  describe "AutoApprove" do
    test "approves an eligible rebuild in authoritative mode; off and the switch turn it off" do
      slug = project(["ok", "ok"])
      assert AutoApprove.decision("rebuild_guest_image", args(slug)) == :approve

      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
      assert AutoApprove.decision("rebuild_guest_image", args(slug)) == :approve

      Application.put_env(:ops_center, :agent_auto_approve,
        mode: :authoritative,
        tools: [],
        image_rebuild: false
      )

      assert AutoApprove.decision("rebuild_guest_image", args(slug)) == :no

      Application.put_env(:ops_center, :agent_auto_approve, mode: :off, tools: [])
      assert AutoApprove.decision("rebuild_guest_image", args(slug)) == :no
    end

    test "a single-homed rebuild falls through to the tool rule (a human in authoritative mode)" do
      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
      assert AutoApprove.decision("rebuild_guest_image", args(project(["ok"]))) == :no
    end

    test "an eligible proposal is created approved by policy; a single-homed one awaits a human",
         %{agent: agent} do
      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])

      assert {:ok, %{"proposal_status" => "approved", "proposal_id" => id}} =
               propose(agent, args(project(["ok", "ok"])))

      {:ok, ok} = AgentActionProposal.get(id, authorize?: false)
      assert ok.approved_by_email == AutoApprove.approver()
      assert AutoApprove.policy_approved?(ok)

      assert {:ok, %{"proposal_status" => "awaiting_approval"}} =
               propose(agent, args(project(["ok"])))
    end

    test "the approval is re-checked at dispatch: a replica that went down revokes it", %{
      agent: agent
    } do
      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
      slug = project(["ok", "ok"])

      {:ok, %{"proposal_id" => id}} = propose(agent, args(slug))
      {:ok, proposal} = AgentActionProposal.get(id, authorize?: false)
      assert AutoApprove.policy_approved?(proposal)

      Repo.query!(
        "UPDATE replica_states SET health = 'down' WHERE id = (SELECT rs.id FROM replica_states rs JOIN projects p ON p.id = rs.project_id WHERE p.slug = $1 LIMIT 1)",
        [slug]
      )

      refute AutoApprove.policy_approved?(proposal)
    end
  end

  defp propose(actor, tool_args) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "alert",
      trigger_id: "t-#{System.unique_integer([:positive])}",
      proposed_action: "Rebuild the guest image of the deployed commit.",
      tool_name: "rebuild_guest_image",
      tool_args: tool_args
    })
    |> Ash.run_action(actor: actor)
  end

  defp drain_recollect_tasks(attempts \\ 5)
  defp drain_recollect_tasks(0), do: :ok

  defp drain_recollect_tasks(attempts) do
    _ = :sys.get_state(Recollect.TaskSupervisor)

    case Task.Supervisor.children(Recollect.TaskSupervisor) do
      [] ->
        :ok

      children ->
        Enum.each(children, fn pid ->
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
        end)

        drain_recollect_tasks(attempts - 1)
    end
  end

  defp use_noop_recollect_embedding do
    original_embedding = Application.get_env(:recollect, :embedding, [])
    original_logger_level = Logger.level()

    Application.put_env(
      :recollect,
      :embedding,
      Keyword.put(original_embedding, :provider, OpsCenter.Support.RecollectNoopEmbeddingProvider)
    )

    Logger.configure(level: :error)

    on_exit(fn ->
      Application.put_env(:recollect, :embedding, original_embedding)
      Logger.configure(level: original_logger_level)
    end)
  end
end

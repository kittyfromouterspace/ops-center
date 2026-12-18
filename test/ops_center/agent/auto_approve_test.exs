defmodule OpsCenter.Agent.AutoApproveTest do
  @moduledoc """
  B-1611 — per-action graduation. Shadow annotates and changes nothing;
  authoritative approves ONLY listed, guarded, executable tools; de-listing a
  tool revokes its pending policy approvals at dispatch; forbidden and
  reconciler-owned tools are never touched.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Domain.ActionDispatch
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Factory

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)

    prior = Application.get_env(:ops_center, :agent_auto_approve)
    on_exit(fn -> Application.put_env(:ops_center, :agent_auto_approve, prior || []) end)

    %{agent: Factory.create!(:user, %{agent_principal: true})}
  end

  defp configure(mode, tools), do: Application.put_env(:ops_center, :agent_auto_approve, mode: mode, tools: tools)

  defp propose(actor, tool, args \\ %{"project" => "nope", "server" => "server4"}) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "alert",
      trigger_id: "t-#{System.unique_integer([:positive])}",
      proposed_action: "Do #{tool}.",
      tool_name: tool,
      tool_args: args
    })
    |> Ash.run_action(actor: actor)
  end

  describe "decision/1" do
    test "shadow would approve any guarded executable tool, and nothing else" do
      configure(:shadow, [])
      assert AutoApprove.decision("recycle_vm") == :would_approve
      assert AutoApprove.decision(:rebuild_guest_image) == :would_approve
      assert AutoApprove.decision("repin_project") == :no
      assert AutoApprove.decision("deploy") == :no
      assert AutoApprove.decision("not_a_tool_#{System.unique_integer([:positive])}") == :no
    end

    test "authoritative approves only listed tools" do
      configure(:authoritative, ["recycle_vm"])
      assert AutoApprove.decision("recycle_vm") == :approve
      assert AutoApprove.decision("rebuild_guest_image") == :no
    end

    test "a forbidden tool is never approved even when listed" do
      configure(:authoritative, ["deploy", "ansible_apply", "repin_project"])
      assert AutoApprove.decision("deploy") == :no
      assert AutoApprove.decision("ansible_apply") == :no
      assert AutoApprove.decision("repin_project") == :no
    end

    test "off does nothing" do
      configure(:off, ["recycle_vm"])
      assert AutoApprove.decision("recycle_vm") == :no
    end
  end

  test "shadow: the proposal stays awaiting approval and carries the annotation", %{agent: agent} do
    configure(:shadow, [])
    assert {:ok, result} = propose(agent, "recycle_vm")
    assert result["proposal_status"] == "awaiting_approval"

    assert %{
             "mode" => "shadow",
             "verdict" => "would_approve",
             "executed_30d" => 0,
             "failed_30d" => 0
           } =
             result["policy_result"]["auto_approve"]
  end

  test "authoritative + listed: approved by policy, and dispatchable", %{agent: agent} do
    configure(:authoritative, ["recycle_vm"])
    assert {:ok, result} = propose(agent, "recycle_vm")
    assert result["proposal_status"] == "approved"

    # Dispatch passes the approval gate; the action itself is then refused by
    # VmRecycle's fences (unknown project) — the fences stay the safety net.
    assert {:error, error} = dispatch(agent, result["proposal_id"])
    msg = Exception.message(error)
    assert msg =~ "recycle_vm refused"
    refute msg =~ "not bound to a human approver"
  end

  test "authoritative + unlisted: awaits a human as before", %{agent: agent} do
    configure(:authoritative, ["rebuild_guest_image"])
    assert {:ok, result} = propose(agent, "recycle_vm")
    assert result["proposal_status"] == "awaiting_approval"
  end

  test "de-listing a tool revokes its pending policy approval at dispatch", %{agent: agent} do
    configure(:authoritative, ["recycle_vm"])

    assert {:ok, %{"proposal_status" => "approved", "proposal_id" => id}} =
             propose(agent, "recycle_vm")

    configure(:shadow, [])
    assert {:error, error} = dispatch(agent, id)
    assert Exception.message(error) =~ "not bound to a human approver"
  end

  describe "shadow mode only annotates (B-4845)" do
    test "a policy-class approval is reported as :would_approve, not :approve" do
      configure(:shadow, [])
      dry = %{"server" => "server5", "packages" => ["pyjwt"], "dry_run" => true}

      assert AutoApprove.decision("apply_host_updates", dry) == :would_approve

      assert AutoApprove.decision("reboot_host", %{"server" => "s", "dry_run" => true}) ==
               :would_approve
    end

    test "shadow_policy_approvals: true restores policy approvals in shadow (migration switch)" do
      Application.put_env(:ops_center, :agent_auto_approve,
        mode: :shadow,
        tools: [],
        shadow_policy_approvals: true
      )

      dry = %{"server" => "server5", "packages" => ["pyjwt"], "dry_run" => true}
      assert AutoApprove.decision("apply_host_updates", dry) == :approve
    end

    test "a shadow-mode dry-run proposal is created awaiting a human", %{agent: agent} do
      configure(:shadow, [])

      {:ok, result} =
        propose(agent, "apply_host_updates", %{
          "server" => "server5",
          "packages" => ["pyjwt"],
          "dry_run" => true
        })

      assert result["proposal_status"] == "awaiting_approval"
    end
  end

  describe "dry runs are graduated by construction" do
    test "a simulation is approved in authoritative mode, never when off" do
      dry = %{"server" => "server5", "packages" => ["pyjwt"], "dry_run" => true}

      configure(:authoritative, [])
      assert AutoApprove.decision("apply_host_updates", dry) == :approve

      assert AutoApprove.decision("reboot_host", %{"server" => "s", "dry_run" => true}) ==
               :approve

      configure(:off, [])
      assert AutoApprove.decision("apply_host_updates", dry) == :no
    end

    test "the real apply, and dry_run on any other tool, stay gated" do
      configure(:shadow, [])

      assert AutoApprove.decision("apply_host_updates", %{"server" => "s", "packages" => ["x"]}) ==
               :would_approve

      assert AutoApprove.decision("apply_host_updates", %{"dry_run" => "true"}) == :would_approve
      assert AutoApprove.decision("recycle_vm", %{"dry_run" => true}) == :would_approve
      assert AutoApprove.decision("deploy", %{"dry_run" => true}) == :no
    end

    test "an apt dry-run proposal is created approved and passes the dispatch gate",
         %{agent: agent} do
      configure(:authoritative, [])

      assert {:ok, %{"proposal_status" => "approved", "proposal_id" => id}} =
               propose(agent, "apply_host_updates", %{
                 "server" => "server-nope",
                 "packages" => ["pyjwt"],
                 "dry_run" => true
               })

      # Past the approval gate; the dispatcher itself then refuses (no such server).
      case dispatch(agent, id) do
        {:error, error} -> refute Exception.message(error) =~ "not bound to a human approver"
        {:ok, _} -> :ok
      end
    end
  end

  describe "a real apt apply that replays a proven dry run" do
    @dry_outcome "dry run on server5: 1 package(s) would change — python3-jwt 2.10.1-4ubuntu1 → 2.10.1-4ubuntu1.1"

    test "dry-run outcomes parse into name → target version" do
      assert AutoApprove.dry_run_changes(@dry_outcome) == %{"python3-jwt" => "2.10.1-4ubuntu1.1"}

      assert AutoApprove.dry_run_changes("dry run on s: 2 package(s) would change — a 1 → 2, lib-b 0.1 → 0.2") == %{
               "a" => "2",
               "lib-b" => "0.2"
             }

      assert AutoApprove.dry_run_changes("dry run on s: 0 package(s) would change") == %{}
    end

    test "only pinned, non-denylisted, bounded specs are candidates" do
      assert {:ok, [{"python3-jwt", "2.10.1-4ubuntu1.1"}]} =
               AutoApprove.safe_pins(["python3-jwt=2.10.1-4ubuntu1.1"])

      assert AutoApprove.safe_pins(["python3-jwt"]) == :error
      assert AutoApprove.safe_pins(["postgresql-17=17.7-1"]) == :error
      assert AutoApprove.safe_pins(["linux-image-7.0.0-34-generic=7.0.0-34.34"]) == :error
      assert AutoApprove.safe_pins(["openssh-server=1:9.9p1-1"]) == :error
      assert AutoApprove.safe_pins(["haproxy=3.2.4-1"]) == :error
      assert AutoApprove.safe_pins(Enum.map(1..11, &"lib#{&1}=1")) == :error
    end

    test "approved when an executed dry run on the same server resolved exactly those pins",
         %{agent: agent} do
      configure(:authoritative, [])
      executed_dry_run!(agent, "server5", @dry_outcome)

      apply = %{"server" => "server5", "packages" => ["python3-jwt=2.10.1-4ubuntu1.1"]}
      assert AutoApprove.decision("apply_host_updates", apply) == :approve

      # another server, another version, an extra package, or the switch off: human
      assert AutoApprove.decision("apply_host_updates", %{apply | "server" => "server6"}) ==
               :no

      assert AutoApprove.decision("apply_host_updates", %{
               apply
               | "packages" => ["python3-jwt=2.10.1-4ubuntu1.2"]
             }) == :no

      assert AutoApprove.decision("apply_host_updates", %{
               apply
               | "packages" => ["python3-jwt=2.10.1-4ubuntu1.1", "curl=8.18.0-1ubuntu2.5"]
             }) == :no

      Application.put_env(:ops_center, :agent_auto_approve,
        mode: :authoritative,
        tools: [],
        apply_updates: false
      )

      assert AutoApprove.decision("apply_host_updates", apply) == :no

      configure(:off, [])
      assert AutoApprove.decision("apply_host_updates", apply) == :no
    end
  end

  defp executed_dry_run!(actor, server, outcome) do
    {:ok, %{"proposal_id" => id}} =
      propose(actor, "apply_host_updates", %{
        "server" => server,
        "packages" => ["pyjwt"],
        "dry_run" => true
      })

    proposal = Ash.get!(AgentActionProposal, id, authorize?: false)

    {:ok, _} =
      AgentActionProposal.mark_executed(proposal, "k-#{id}", outcome, authorize?: false)
  end

  test "a reconciler-owned tool is rejected before graduation can see it", %{agent: agent} do
    configure(:authoritative, ["repin_project"])
    assert {:ok, result} = propose(agent, "repin_project", %{})
    assert result["proposal_status"] == "rejected"
  end

  defp dispatch(actor, proposal_id) do
    ActionDispatch
    |> Ash.ActionInput.for_action(:dispatch, %{proposal_id: proposal_id})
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

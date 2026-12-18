defmodule OpsCenter.Agent.UnitRestartTest do
  @moduledoc """
  B-2456: restart_host_unit approved by policy outside the database /
  control / access path; the Dispatcher's fences stay the safety net.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.UnitRestart
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Factory

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)

    prior = Application.get_env(:ops_center, :agent_auto_approve)
    on_exit(fn -> Application.put_env(:ops_center, :agent_auto_approve, prior || []) end)
    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])

    %{agent: Factory.create!(:user, %{agent_principal: true})}
  end

  defp args(unit), do: %{"server" => "server6", "unit" => unit}

  describe "eligible?/2" do
    test "an ordinary unit on a named server is eligible" do
      for unit <- ~w(victorialogs.service fail2ban.service meilisearch.service podman.service
                     site-a-tunnel.service) do
        assert UnitRestart.eligible?("restart_host_unit", args(unit)), unit
      end
    end

    test "the database, edge, control and access path stays human" do
      for unit <-
            ~w(pgbouncer pgbouncer.service pgbouncer-admin pg-replica-proxy.service
               postgresql@17-main.service patroni.service etcd.service haproxy.service
               fusebox fusebox.service sshd.service wireguard.service wg-quick@wg0.service
               nftables.service systemd-networkd.service PgBouncer.service) do
        refute UnitRestart.eligible?("restart_host_unit", args(unit)), unit
      end
    end

    test "another tool, or a missing server / unit, is not eligible" do
      refute UnitRestart.eligible?("reboot_host", args("fail2ban.service"))
      refute UnitRestart.eligible?("restart_host_unit", %{"unit" => "fail2ban.service"})
      refute UnitRestart.eligible?("restart_host_unit", %{"server" => "server6"})
      refute UnitRestart.eligible?("restart_host_unit", %{"server" => "server6", "unit" => ""})
      refute UnitRestart.eligible?("restart_host_unit", nil)
    end
  end

  describe "AutoApprove" do
    test "approves an eligible restart in authoritative mode; off and the switch turn it off" do
      assert AutoApprove.decision("restart_host_unit", args("fail2ban.service")) == :approve

      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
      assert AutoApprove.decision("restart_host_unit", args("fail2ban.service")) == :approve

      Application.put_env(:ops_center, :agent_auto_approve,
        mode: :authoritative,
        tools: [],
        unit_restart: false
      )

      assert AutoApprove.decision("restart_host_unit", args("fail2ban.service")) == :no

      Application.put_env(:ops_center, :agent_auto_approve, mode: :off, tools: [])
      assert AutoApprove.decision("restart_host_unit", args("fail2ban.service")) == :no
    end

    test "a denylisted unit falls through to the tool rule (a human in authoritative mode)" do
      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
      assert AutoApprove.decision("restart_host_unit", args("pgbouncer.service")) == :no
    end

    test "an eligible proposal is created approved by policy; a pgbouncer one awaits a human",
         %{agent: agent} do
      Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])

      assert {:ok, %{"proposal_status" => "approved", "proposal_id" => id}} =
               propose(agent, args("fail2ban.service"))

      {:ok, ok} = OpsCenter.Domain.AgentActionProposal.get(id, authorize?: false)
      assert ok.approved_by_email == AutoApprove.approver()
      assert AutoApprove.policy_approved?(ok)

      assert {:ok, %{"proposal_status" => "awaiting_approval"}} =
               propose(agent, args("pgbouncer.service"))
    end
  end

  describe "B-2556: an incident restart is always a human's" do
    defp incident(unit), do: Map.merge(args(unit), %{"reason" => "incident", "situation_id" => Ecto.UUID.generate()})

    test "never eligible, never auto-approved: not by the unit rule, not as a graduated tool" do
      assert UnitRestart.incident?("restart_host_unit", incident("systemd-resolved.service"))
      refute UnitRestart.incident?("restart_host_unit", args("systemd-resolved.service"))
      refute UnitRestart.eligible?("restart_host_unit", incident("systemd-resolved.service"))

      for mode <- [:shadow, :authoritative] do
        Application.put_env(:ops_center, :agent_auto_approve,
          mode: mode,
          tools: ["restart_host_unit"]
        )

        assert AutoApprove.decision("restart_host_unit", incident("systemd-resolved.service")) ==
                 :no,
               "#{mode}"
      end

      # The same unit WITHOUT the incident reason is still the ordinary owed path.
      assert AutoApprove.decision("restart_host_unit", args("systemd-resolved.service")) ==
               :approve
    end

    test "an incident proposal is created awaiting a human", %{agent: agent} do
      Application.put_env(:ops_center, :agent_auto_approve,
        mode: :authoritative,
        tools: ["restart_host_unit"]
      )

      assert {:ok, %{"proposal_status" => "awaiting_approval"}} =
               propose(agent, incident("systemd-resolved.service"))
    end
  end

  defp propose(actor, tool_args) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "alert",
      trigger_id: "t-#{System.unique_integer([:positive])}",
      proposed_action: "Restart the unit.",
      tool_name: "restart_host_unit",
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

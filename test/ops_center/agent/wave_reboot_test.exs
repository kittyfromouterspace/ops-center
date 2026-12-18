defmodule OpsCenter.Agent.WaveRebootTest do
  @moduledoc "B-3046: a wave's single human approval covers its own hosts' reboots, re-checked at dispatch."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Agent.WaveReboot
  alias OpsCenter.Domain.RebootWave

  setup do
    prev = Application.get_env(:ops_center, :agent_auto_approve)
    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
    on_exit(fn -> Application.put_env(:ops_center, :agent_auto_approve, prev || []) end)
    :ok
  end

  defp gate!(approved_by) do
    {:ok, p} =
      Proposals.author(
        %{
          trigger_type: "maintenance",
          trigger_id: "test-gate-#{System.unique_integer([:positive])}",
          scope_key: "reboot_wave:test",
          proposed_action: "Approve reboot wave",
          diagnosis: "test",
          tool_name: "reboot_wave",
          tool_args: %{},
          memory_refs: []
        },
        nil
      )

    if approved_by do
      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'approved', approved_by_email = $1 WHERE id = $2",
        [approved_by, Ecto.UUID.dump!(p.id)]
      )
    end

    p
  end

  defp wave!(gate, attrs \\ %{}) do
    {:ok, w} =
      RebootWave.create_wave(
        Map.merge(
          %{
            target_key: "server6@k",
            dry_run: false,
            status: :active,
            active_slot: true,
            approval_proposal_id: gate.id,
            hosts: [
              %{"server" => "server6", "host_type" => "server", "state" => "awaiting_approval"}
            ]
          },
          attrs
        ),
        authorize?: false
      )

    w
  end

  defp args(wave, extra \\ %{}), do: Map.merge(%{"server" => "server6", "wave_id" => wave.id}, extra)

  test "reboot_wave is guarded (a human approves it) but never executable" do
    assert %{risk_level: :guarded} = Policy.classify_proposal(:reboot_wave)
    refute :reboot_wave in Policy.executable_tools()
  end

  test "eligible for the wave's own host once a PERSON approved the wave" do
    wave = wave!(gate!("operator@example.com"))
    assert WaveReboot.eligible?("reboot_host", args(wave))
    assert AutoApprove.decision("reboot_host", args(wave)) == :approve
  end

  test "never while the gate is unapproved" do
    refute WaveReboot.eligible?("reboot_host", args(wave!(gate!(nil))))
  end

  test "never when the gate was approved by policy itself" do
    refute WaveReboot.eligible?("reboot_host", args(wave!(gate!("policy:auto-approve"))))
  end

  test "never for another host or a dry-run flag" do
    wave = wave!(gate!("operator@example.com"))
    refute WaveReboot.eligible?("reboot_host", args(wave, %{"server" => "server7"}))
    refute WaveReboot.eligible?("reboot_host", args(wave, %{"dry_run" => true}))
  end

  test "never for a vm host, even one listed in an approved wave" do
    wave =
      wave!(gate!("operator@example.com"), %{
        hosts: [%{"server" => "server6", "host_type" => "vm", "state" => "awaiting_approval"}]
      })

    refute WaveReboot.eligible?("reboot_host", args(wave))
  end

  test "never for a host the wave already finished" do
    wave =
      wave!(gate!("operator@example.com"), %{
        hosts: [%{"server" => "server6", "host_type" => "server", "state" => "done"}]
      })

    refute WaveReboot.eligible?("reboot_host", args(wave)), "a done host is never rebooted twice"
  end

  test "the approval is revoked at dispatch once the wave stops (policy_approved? re-checks)" do
    wave = wave!(gate!("operator@example.com"))
    assert AutoApprove.decision("reboot_host", args(wave)) == :approve

    {:ok, _} = RebootWave.record(wave, %{status: :aborted, active_slot: nil}, authorize?: false)

    # :would_approve is only the shadow annotation every guarded tool gets; the
    # point is that it is no longer :approve.
    refute AutoApprove.decision("reboot_host", args(wave)) == :approve
  end

  test "disabled by wave_reboot: false" do
    wave = wave!(gate!("operator@example.com"))

    Application.put_env(:ops_center, :agent_auto_approve,
      mode: :shadow,
      tools: [],
      wave_reboot: false
    )

    refute AutoApprove.decision("reboot_host", args(wave)) == :approve
  end
end

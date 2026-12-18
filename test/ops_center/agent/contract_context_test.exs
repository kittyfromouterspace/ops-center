defmodule OpsCenter.Agent.ContractContextTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.ContextBuilder
  alias OpsCenter.Agent.ContractContext
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Factory

  test "chat system prompt includes manifest authority before live state" do
    prompt = ContextBuilder.build_chat_system_prompt("Can you fix an alert?")

    assert prompt =~ "## OpsCenter Hard Contract"
    assert prompt =~ "`docs/manifest.md` wins"
    assert prompt =~ "No manual deploys"
    assert prompt =~ "## Current System State"

    {contract_offset, _} = :binary.match(prompt, "## OpsCenter Hard Contract")
    {state_offset, _} = :binary.match(prompt, "## Current System State")

    assert contract_offset < state_offset
  end

  test "chat system prompt orders contract, live state, memory, then task" do
    prompt =
      ContextBuilder.build_chat_system_prompt("Why is the cron failing?",
        log_context: "recent warning log",
        memory_context: "## Retrieved Operational Memory\n\nhistorical lesson"
      )

    {contract_offset, _} = :binary.match(prompt, "## OpsCenter Hard Contract")
    {state_offset, _} = :binary.match(prompt, "## Current System State")
    {logs_offset, _} = :binary.match(prompt, "## Recent Logs")
    {memory_offset, _} = :binary.match(prompt, "## Retrieved Operational Memory")
    {task_offset, _} = :binary.match(prompt, "## Operator Task")

    assert contract_offset < state_offset
    assert state_offset < logs_offset
    assert logs_offset < memory_offset
    assert memory_offset < task_offset
  end

  test "chat system prompt tolerates project health checks without consul node fields" do
    {:ok, _check} =
      HealthCheck.create(
        %{
          name: "ops_center/health",
          check_type: :http,
          status: :critical,
          output: "No running VMs",
          checked_at: DateTime.utc_now()
        },
        authorize?: false
      )

    prompt = ContextBuilder.build_chat_system_prompt("What is unhealthy?")

    assert prompt =~ "ops_center/health"
    assert prompt =~ "No running VMs"
  end

  test "chat system prompt states the read-only no-tools capability boundary (B-250)" do
    prompt = ContextBuilder.build_chat_system_prompt("pull the live state")

    # The agent must not imply it can fetch fresh state or execute.
    assert prompt =~ "NO ability to fetch fresh state"
    assert prompt =~ "NEVER invent data"
    assert prompt =~ "NEVER fabricate API endpoints"
    assert prompt =~ ~s(no reconciler "force state")
    refute prompt =~ "autonomous infrastructure operator"
  end

  test "contract context refuses firefighting-via-approval and reconciler override (B-250)" do
    context = ContractContext.build(:compact)

    assert context =~ "approval gate is NOT a path to execute a refused firefight"
    assert context =~ "No reconciler override primitive"
    assert context =~ "writing facts"
  end

  test "system state surfaces non-converged reconciler decisions from data (B-250)" do
    project = Factory.create!(:project, %{slug: "meili-rss"})
    server = Factory.create!(:server, %{name: "server5"})

    {:ok, _decision} =
      ReconcilerDecision.record(
        %{
          project_id: project.id,
          server_id: server.id,
          decision: :await_rolling_peer,
          reason: "waiting for peer",
          desired_version: "637b2f7ab55e0011",
          observed_version: "f83f0104e7a70022",
          shadow: false
        },
        authorize?: false
      )

    prompt = ContextBuilder.build_chat_system_prompt("why is the swap stuck?")

    assert prompt =~ "### Reconciler"
    assert prompt =~ "meili-rss/server5"
    assert prompt =~ "loop=await_rolling_peer"
    # desired ≠ observed must render the real (truncated) hashes, not invented ones.
    assert prompt =~ "637b2f7ab55e"
    assert prompt =~ "f83f0104e7a7"
  end

  test "missing contract docs degrade with explicit warning" do
    context = ContractContext.build(:compact, base_paths: ["docs/playbook/not-present.md"])

    assert context =~ "WARNING: missing contract source `docs/playbook/not-present.md`"
    assert context =~ "continue conservatively"
  end

  test "full mode includes source excerpts" do
    context = ContractContext.build(:full, base_paths: ["docs/playbook/01-hard-rules.md"])

    assert context =~ "### Source: docs/playbook/01-hard-rules.md"
    assert context =~ "R1. No manual deploys"
  end
end

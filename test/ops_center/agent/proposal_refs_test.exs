defmodule OpsCenter.Agent.ProposalRefsTest do
  @moduledoc """
  B-2457: an alert / log-finding reference is checked when the proposal is
  authored. The shapes are the agent's real ones from 2026-10/11.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.ProposalRefs
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Factory

  defp finding!(attrs \\ %{}) do
    Ash.Seed.seed!(
      LogFinding,
      Map.merge(
        %{
          rule_name: :test_rule,
          scope_key: "scope-#{System.unique_integer([:positive])}",
          severity: :warning,
          status: :new,
          message: "test"
        },
        attrs
      )
    )
  end

  defp ack(id), do: ProposalRefs.resolve("acknowledge_alert", %{"alert_id" => id, "note" => "n"})

  describe "alert ids" do
    test "a full id of an open alert passes unchanged" do
      alert = Factory.create!(:alert)
      assert {:ok, %{"alert_id" => id, "note" => "n"}} = ack(alert.id)
      assert id == alert.id
      assert {:ok, _} = ack(String.upcase(alert.id))
    end

    test "a unique 8-char prefix is expanded to the full id" do
      alert = Factory.create!(:alert)
      assert {:ok, %{"alert_id" => id}} = ack(String.slice(alert.id, 0, 8))
      assert id == alert.id
    end

    test "a real prefix with an invented tail resolves to the open alert it starts like" do
      alert = Factory.create!(:alert)
      <<head::binary-size(9), _::binary>> = alert.id
      invented = head <> "bda9-4ff2-a0c7-9d2518553186"
      refute invented == alert.id

      assert {:ok, %{"alert_id" => id}} = ack(invented)
      assert id == alert.id
    end

    test "a resolved alert is refused — nothing left to acknowledge" do
      alert = Factory.create!(:alert, status: :resolved)
      assert {:error, msg} = ack(alert.id)
      assert msg =~ "already resolved"
    end

    test "an unknown id, a non-id and a dead prefix are refused with a usable message" do
      assert {:error, msg} = ack(Ash.UUID.generate())
      assert msg =~ "no alert has that id"
      assert msg =~ "active_alerts"

      assert {:error, msg} = ack("healthcheck_other_app_health_timeout_2026-10-08")
      assert msg =~ "not an alert id"

      assert {:error, _} = ack("ffffffff")
    end

    test "an ambiguous prefix lists the candidates; a too-short one is not an id" do
      a = Factory.create!(:alert, id: "abcdef12-0000-4000-8000-000000000001")
      b = Factory.create!(:alert, id: "abcdef12-0000-4000-8000-000000000002")

      assert {:error, msg} = ack("abcdef12")
      assert msg =~ "ambiguous"
      assert msg =~ a.id
      assert msg =~ b.id

      assert {:error, msg} = ack("abc")
      assert msg =~ "not an alert id"
    end
  end

  describe "log finding ids" do
    test "a full id, a prefix and an open finding's scope_key all resolve" do
      f = finding!(%{scope_key: "sre/evaluate-rule-sre-timeouts"})
      tool = "attach_log_finding_diagnosis"

      assert {:ok, %{"finding_id" => id}} = ProposalRefs.resolve(tool, %{"finding_id" => f.id})
      assert id == f.id

      assert {:ok, %{"finding_id" => ^id}} =
               ProposalRefs.resolve(tool, %{"finding_id" => String.slice(f.id, 0, 8)})

      assert {:ok, %{"finding_id" => ^id}} =
               ProposalRefs.resolve(tool, %{"finding_id" => "sre/evaluate-rule-sre-timeouts"})
    end

    test "a ticket number where a finding id belongs is refused" do
      assert {:error, msg} =
               ProposalRefs.resolve("attach_log_finding_diagnosis", %{"finding_id" => "B-2022"})

      assert msg =~ "not a log finding id"
    end

    test "a resolved finding's scope_key does not match" do
      finding!(%{scope_key: "gone-scope", status: :resolved})

      assert {:error, _} =
               ProposalRefs.resolve("attach_log_finding_diagnosis", %{
                 "finding_id" => "gone-scope"
               })
    end
  end

  test "other tools are untouched" do
    args = %{"server" => "server4", "unit" => "x.service"}
    assert ProposalRefs.resolve("restart_host_unit", args) == {:ok, args}
  end

  describe "authoring" do
    setup do
      use_noop_recollect_embedding()
      %{agent: Factory.create!(:user, %{agent_principal: true})}
    end

    test "a bad alert id authors nothing and says why; a prefix is stored expanded", %{
      agent: agent
    } do
      assert {:error, error} = propose(agent, %{"alert_id" => "92c65270"})
      assert Exception.message(error) =~ "Nothing was authored"

      alert = Factory.create!(:alert)

      assert {:ok, %{"proposal_id" => pid}} =
               propose(agent, %{"alert_id" => String.slice(alert.id, 0, 8)})

      {:ok, p} = OpsCenter.Domain.AgentActionProposal.get(pid, authorize?: false)
      assert p.tool_args["alert_id"] == alert.id
    end
  end

  defp propose(actor, tool_args) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "alert",
      trigger_id: "t-#{System.unique_integer([:positive])}",
      proposed_action: "Acknowledge.",
      tool_name: "acknowledge_alert",
      tool_args: tool_args
    })
    |> Ash.run_action(actor: actor)
  end

  defp use_noop_recollect_embedding do
    original = Application.get_env(:recollect, :embedding, [])

    Application.put_env(
      :recollect,
      :embedding,
      Keyword.put(original, :provider, OpsCenter.Support.RecollectNoopEmbeddingProvider)
    )

    on_exit(fn -> Application.put_env(:recollect, :embedding, original) end)
  end
end

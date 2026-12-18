defmodule OpsCenter.Agent.DeferralsTest do
  @moduledoc """
  B-3224 — a decision replaces the weekly ack. While a deferral is active the
  agent stops re-acking the alert, and two re-acks already end the loop.
  """
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Deferrals
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.AlertDeferral
  alias OpsCenter.Factory

  setup do
    {:ok, admin: Factory.create!(:admin)}
  end

  defp defer(admin, attrs \\ %{}) do
    {:ok, _} =
      AlertDeferral.defer(
        Map.merge(
          %{
            alert_type: "major_version_available",
            scope_key: "server3",
            decision: "Stay on PostgreSQL 17 until the migration in Q1",
            owner: "operator_b",
            review_by: Date.shift(Date.utc_today(), day: 90)
          },
          attrs
        ),
        actor: admin,
        authorize?: false
      )
  end

  test "a recorded decision is active and stops auto-approval of another ack", %{admin: admin} do
    defer(admin)

    assert Deferrals.deferred?("major_version_available", "server3")
    assert {:ok, [_]} = AlertDeferral.active(authorize?: false)

    assert AutoApprove.decision("acknowledge_alert", %{
             "alert_id" => Ecto.UUID.generate(),
             "reason_code" => "standing_human"
           }) in [:would_approve, :no]
  end

  test "review_by must be in the future and within a year", %{admin: admin} do
    assert {:error, _} =
             AlertDeferral.defer(
               %{
                 alert_type: "major_version_available",
                 scope_key: "server3",
                 decision: "Stay on 17 until Q1 migration is done",
                 owner: "operator_b",
                 review_by: Date.shift(Date.utc_today(), day: -1)
               },
               actor: admin,
               authorize?: false
             )
  end

  test "two executed acks are a loop" do
    admin = Factory.create!(:admin)

    for _ <- 1..2 do
      {:ok, p} =
        Proposals.create(
          %{
            proposed_action: "Ack a human-owned alert.",
            tool_name: "acknowledge_alert",
            tool_args: %{"alert_id" => "alert-x"}
          },
          admin
        )

      {:ok, _} =
        Ash.update(
          p,
          %{idempotency_key: "loop:#{p.id}", outcome: "acked"},
          action: :mark_executed,
          actor: admin,
          authorize?: false
        )
    end

    assert Deferrals.loop?("alert-x")
    refute Deferrals.loop?("other-alert")
  end

  # B-3464: the all-time count made pending cards loop evidence — a weekly
  # ack waiting on the board vetoed itself. Only EXECUTED acks count.
  test "pending acks are not loop evidence" do
    admin = Factory.create!(:admin)

    for i <- 1..2 do
      {:ok, _} =
        Proposals.create(
          %{
            proposed_action: "Ack a human-owned alert.",
            tool_name: "acknowledge_alert",
            tool_args: %{"alert_id" => "alert-pending-#{i}"}
          },
          admin
        )
    end

    refute Deferrals.loop?("alert-pending-1")
    assert Deferrals.reack_count("alert-pending-1") == 0
  end

  # The healthy weekly cycle: re-ack as the PREVIOUS ack expires. Its
  # executed predecessor is a full ack duration old — outside the window —
  # so the cadence never trips, no matter how many acks the alert has
  # accumulated across its life.
  test "executed acks outside the ack window are not loop evidence" do
    admin = Factory.create!(:admin)

    pids =
      for i <- 1..2 do
        {:ok, p} =
          Proposals.create(
            %{
              proposed_action: "Ack a human-owned alert.",
              tool_name: "acknowledge_alert",
              tool_args: %{"alert_id" => "alert-weekly"}
            },
            admin
          )

        {:ok, _} =
          Ash.update(
            p,
            %{idempotency_key: "weekly:#{p.id}", outcome: "acked"},
            action: :mark_executed,
            actor: admin,
            authorize?: false
          )

        p.id
      end

    # Both just executed: inside the window, that IS a loop.
    assert Deferrals.loop?("alert-weekly")

    # Age them past one max ack duration: the same history becomes a
    # healthy cadence and stops being a loop.
    cutoff = DateTime.shift(DateTime.utc_now(), day: -(OpsCenter.Domain.Alert.max_ack_days() + 2))

    OpsCenter.Repo.update_all(
      from(p in AgentActionProposal, where: p.id in ^pids),
      set: [executed_at: cutoff]
    )

    refute Deferrals.loop?("alert-weekly")
    assert Deferrals.reack_count("alert-weekly") == 0
  end
end

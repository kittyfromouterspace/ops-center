defmodule OpsCenter.Monitoring.AlertAcknowledgementTest do
  @moduledoc """
  B-1538: an acknowledgement has to outlive the rule tick that follows it.

  `Alert.upsert_for_service` lists `:status` in `upsert_fields`, and
  `Monitoring.dispatch/1` used to pass a hardcoded `status: :active` on every
  evaluation of a still-firing finding. So acknowledging an alert set
  `:acknowledged` and the next tick — often seconds later — put it straight back
  to `:active`. `acknowledged_until` survived (it is not an upsert field), which
  is why the only observable effect was the Discord notify going quiet: the row
  itself never left the board, and an operator who had triaged something four
  times saw it four times.

  These tests pin the three transitions `Monitoring.next_status/1` now computes,
  and the bound that stops a mute becoming permanent.
  """
  use OpsCenter.DataCase, async: true

  alias Ash.Error.Invalid
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring

  defp alert(attrs \\ %{}) do
    Alert.upsert_for_service!(
      Map.merge(
        %{
          service_name: "svc/#{System.unique_integer([:positive])}",
          alert_type: :dep_vulnerable,
          severity: :warning,
          status: :active,
          message: "cowlib 2.20.0 has an advisory",
          notified_at: nil,
          metadata: %{}
        },
        attrs
      ),
      authorize?: false
    )
  end

  describe "next_status/1 — the transition a re-observed finding takes" do
    test "a live acknowledgement is preserved, so the mute survives the tick" do
      acked = %{
        status: :acknowledged,
        acknowledged_until: DateTime.shift(DateTime.utc_now(), hour: 3)
      }

      assert Monitoring.next_status(acked) == :acknowledged
    end

    test "an EXPIRED acknowledgement lapses back to active on its own" do
      lapsed = %{
        status: :acknowledged,
        acknowledged_until: DateTime.shift(DateTime.utc_now(), minute: -1)
      }

      # Nothing has to remember to un-mute: a condition that is still true comes
      # back by itself the moment the deadline passes.
      assert Monitoring.next_status(lapsed) == :active
    end

    test "an acknowledged row with no deadline is not a mute" do
      assert Monitoring.next_status(%{status: :acknowledged, acknowledged_until: nil}) == :active
    end

    test "a resolved alert that re-fires comes back to active" do
      # The behaviour the old hardcoded `status: :active` existed to produce; it
      # must survive the fix.
      assert Monitoring.next_status(%{status: :resolved, acknowledged_until: nil}) == :active
    end

    test "a brand new finding is active" do
      assert Monitoring.next_status(nil) == :active
    end
  end

  describe "acknowledge/3" do
    test "drops the alert out of the :active read and into :acknowledged" do
      a = alert()
      until = DateTime.shift(DateTime.utc_now(), hour: 2)

      {:ok, acked} =
        Alert.acknowledge(a, until, %{ack_reason: "B-1429: build_agent needs nothing"}, authorize?: false)

      assert acked.status == :acknowledged
      assert acked.ack_reason == "B-1429: build_agent needs nothing"

      active_ids = [authorize?: false] |> Alert.active!() |> Enum.map(& &1.id)
      refute a.id in active_ids

      acked_ids = [authorize?: false] |> Alert.acknowledged!() |> Enum.map(& &1.id)
      assert a.id in acked_ids
    end

    test "a long acknowledgement must say why" do
      a = alert()
      until = DateTime.shift(DateTime.utc_now(), hour: 6)

      assert {:error, %Invalid{}} = Alert.acknowledge(a, until, authorize?: false)
    end

    test "a short acknowledgement needs no reason" do
      a = alert()
      until = DateTime.shift(DateTime.utc_now(), minute: 10)

      assert {:ok, acked} = Alert.acknowledge(a, until, authorize?: false)
      assert acked.status == :acknowledged
    end

    test "every acknowledgement expires — nothing reaches past the ceiling" do
      a = alert()
      until = DateTime.shift(DateTime.utc_now(), day: Alert.max_ack_days() + 1)

      assert {:error, %Invalid{}} =
               Alert.acknowledge(a, until, %{ack_reason: "forever"}, authorize?: false)
    end

    test "a deadline in the past is refused rather than silently muting nothing" do
      a = alert()
      until = DateTime.shift(DateTime.utc_now(), minute: -5)

      assert {:error, %Invalid{}} =
               Alert.acknowledge(a, until, %{ack_reason: "stale"}, authorize?: false)
    end
  end

  describe "clear_ack/1" do
    test "puts an alert back on the board before its deadline" do
      a = alert()
      until = DateTime.shift(DateTime.utc_now(), hour: 2)

      {:ok, acked} =
        Alert.acknowledge(a, until, %{ack_reason: "B-1421 upstream"}, authorize?: false)

      {:ok, cleared} = Alert.clear_ack(acked, authorize?: false)

      assert cleared.status == :active
      assert is_nil(cleared.acknowledged_until)
      assert is_nil(cleared.ack_reason)
    end
  end

  describe "extend_ack/3" do
    test "keeps the recorded reason when none is supplied" do
      a = alert()
      first = DateTime.shift(DateTime.utc_now(), hour: 2)

      {:ok, acked} =
        Alert.acknowledge(a, first, %{ack_reason: "B-1421: blocked by ua_inspector"}, authorize?: false)

      later = DateTime.shift(DateTime.utc_now(), hour: 5)
      {:ok, extended} = Alert.extend_ack(acked, later, authorize?: false)

      # The extension is still justified — by the reason the original gave.
      assert extended.ack_reason == "B-1421: blocked by ua_inspector"
    end
  end

  describe "dispatch/1 — the regression this ticket was filed for" do
    # The finding shape `dispatch/1` consumes. Same alert_type derivation as
    # Monitoring's private alert_type/1: rule module short name, underscored.
    defp finding(service_name) do
      %OpsCenter.Monitoring.Finding{
        rule_module: OpsCenter.Monitoring.Rules.UndeclaredUnit,
        scope_key: service_name,
        severity: :info,
        message: "Undeclared unit falcoctl-artifact-follow.service is running",
        metadata: %{}
      }
    end

    defp reload(alert), do: Ash.get!(Alert, alert.id, authorize?: false)

    test "a live acknowledgement SURVIVES a rule tick that re-observes the finding" do
      scope = "falcoctl-artifact-follow.service/server#{System.unique_integer([:positive])}"

      # First tick opens the alert.
      :ok = Monitoring.dispatch([finding(scope)])
      opened = [authorize?: false] |> Alert.active!() |> Enum.find(&(&1.service_name =~ scope))
      assert opened, "expected the finding to open an alert"

      {:ok, acked} =
        Alert.acknowledge(
          opened,
          DateTime.shift(DateTime.utc_now(), hour: 4),
          %{ack_reason: "B-826: distro unit, to be declared kind: :ignored"},
          authorize?: false
        )

      assert acked.status == :acknowledged

      # The next tick re-observes the SAME still-true finding. Before B-1538 this
      # is the line that undid the acknowledgement.
      :ok = Monitoring.dispatch([finding(scope)])

      assert reload(acked).status == :acknowledged
      assert reload(acked).ack_reason == "B-826: distro unit, to be declared kind: :ignored"
      refute opened.id in Enum.map(Alert.active!(authorize?: false), & &1.id)
    end

    test "an EXPIRED acknowledgement is put back on the board by the next tick" do
      scope = "falcoctl-artifact-follow.service/server#{System.unique_integer([:positive])}"

      :ok = Monitoring.dispatch([finding(scope)])
      opened = [authorize?: false] |> Alert.active!() |> Enum.find(&(&1.service_name =~ scope))

      # Write a lapsed deadline straight to the row — `acknowledge` rightly
      # refuses to create one in the past.
      lapsed =
        Ash.update!(
          opened,
          %{status: :acknowledged},
          action: :update,
          authorize?: false
        )

      lapsed =
        lapsed
        |> Ash.Changeset.for_update(:update, %{})
        |> Ash.Changeset.force_change_attribute(
          :acknowledged_until,
          DateTime.shift(DateTime.utc_now(), minute: -1)
        )
        |> Ash.update!(authorize?: false)

      assert lapsed.status == :acknowledged

      :ok = Monitoring.dispatch([finding(scope)])

      assert reload(lapsed).status == :active
    end
  end
end

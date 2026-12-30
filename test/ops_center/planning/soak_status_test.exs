defmodule OpsCenter.Planning.SoakStatusTest do
  @moduledoc """
  B-835 — `:soak` is "deployed and observing, not yet trusted".

  The status itself is bookkeeping. The part that earns its keep is
  `ValidateSoakWindow`: a ticket's `soak_until` and the rule's `shadow_until/0`
  are two copies of one fact, and two copies with nothing comparing them is
  exactly how `build_server: "server6"` survived nine days past the role moving
  to server7 (B-664/B-833). This pins the comparison.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Planning.BacklogItem

  # A real registered rule, so the test breaks if its shadow window is edited
  # without anyone thinking about the tickets that reference it.
  @rule OpsCenter.Monitoring.Rules.MeiliActivationLag
  @rule_name "OpsCenter.Monitoring.Rules.MeiliActivationLag"

  defp ticket(attrs \\ %{}) do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(
        Map.merge(
          %{
            title: "soak-test-#{System.unique_integer([:positive])}",
            impact: 3,
            complexity: 2
          },
          attrs
        ),
        authorize?: false
      )

    item
  end

  defp soak(item, args) do
    item
    |> Ash.Changeset.for_update(:soak, args)
    |> Ash.update(authorize?: false)
  end

  describe "the status itself" do
    test ":soak is a LIVE status — the ticket still owes a decision" do
      assert :soak in BacklogItem.live_statuses()
    end

    test "it is distinct from :implemented_local, which means the opposite" do
      # implemented_local = code on a checkout, owed a DEPLOY.
      # soak             = deployed, owed a DECISION.
      statuses = MapSet.new(BacklogItem.live_statuses())
      assert :soak in statuses
      assert :implemented_local in statuses
      # Distinct statuses, compared by name — a literal == literal compare is
      # flagged as always-disjoint by set-theoretic checking.
      assert Atom.to_string(:soak) != Atom.to_string(:implemented_local)
    end

    test "soaking records what is watched and when the decision is possible" do
      {:ok, item} =
        soak(ticket(), %{
          summary: "shadow until the window closes",
          soak_until: @rule.shadow_until(),
          soak_rule: @rule_name
        })

      assert item.status == :soak
      assert item.soak_rule == @rule_name
      assert DateTime.compare(item.soak_until, @rule.shadow_until()) == :eq
    end

    test "an open-ended soak is allowed — no date is not an error" do
      {:ok, item} = soak(ticket(), %{summary: "watch it for a while"})
      assert item.status == :soak
      assert is_nil(item.soak_until)
    end
  end

  describe "ValidateSoakWindow — the ticket cannot disagree with the rule" do
    test "a soak_until that contradicts the rule's shadow_until is REFUSED" do
      wrong = DateTime.shift(@rule.shadow_until(), day: 30)

      assert {:error, err} =
               soak(ticket(), %{
                 summary: "claiming a date the running system does not obey",
                 soak_until: wrong,
                 soak_rule: @rule_name
               })

      assert Exception.message(err) =~ "disagrees with"
    end

    test "matching the rule exactly is accepted" do
      assert {:ok, _} =
               soak(ticket(), %{
                 summary: "agrees",
                 soak_until: @rule.shadow_until(),
                 soak_rule: @rule_name
               })
    end

    test "a non-rule soak_rule is accepted — convergers soak too" do
      # A converger graduating :shadow -> :authoritative has the same shape and
      # no shadow_until/0. Refusing would block legitimate bookkeeping.
      assert {:ok, item} =
               soak(ticket(), %{
                 summary: "reconciler mode still :shadow",
                 soak_until: ~U[2026-09-01 00:00:00Z],
                 soak_rule: "config :ops_center, :reconciler_mode"
               })

      assert item.status == :soak
    end

    test "an unknown module name fails OPEN rather than blocking the write" do
      # A rule since renamed or removed must not make a ticket unwritable. The
      # failure we care about is two dates that DISAGREE, not one uncheckable.
      assert {:ok, _} =
               soak(ticket(), %{
                 summary: "rule since renamed",
                 soak_until: ~U[2026-09-01 00:00:00Z],
                 soak_rule: "OpsCenter.Monitoring.Rules.NoSuchRuleEverExisted"
               })
    end

    test "no soak_until means nothing to compare, so the rule name is harmless" do
      assert {:ok, item} = soak(ticket(), %{summary: "open-ended", soak_rule: @rule_name})
      assert is_nil(item.soak_until)
    end
  end

  describe "the guard cannot be walked around" do
    test "the generic :update path is validated too, not just the :soak action" do
      # A guard only on :soak would be bypassed by `update_backlog_item`, which
      # is the tool an agent reaches for first. Same fact, same check, both doors.
      wrong = DateTime.shift(@rule.shadow_until(), day: 30)

      assert {:error, err} =
               ticket()
               |> Ash.Changeset.for_update(:update, %{
                 status: :soak,
                 soak_until: wrong,
                 soak_rule: @rule_name
               })
               |> Ash.update(authorize?: false)

      assert Exception.message(err) =~ "disagrees with"
    end

    test "the error names both dates, so the fix is obvious from the message" do
      wrong = DateTime.shift(@rule.shadow_until(), day: 1)

      {:error, err} =
        soak(ticket(), %{summary: "x", soak_until: wrong, soak_rule: @rule_name})

      msg = Exception.message(err)
      assert msg =~ DateTime.to_iso8601(wrong)
      assert msg =~ DateTime.to_iso8601(@rule.shadow_until())
    end
  end

  describe "soak_due — what can be graduated" do
    test "lists only soaks whose window has elapsed" do
      past = ticket()
      future = ticket()

      # Set an elapsed window directly: the :soak action would refuse an
      # arbitrary date against a real rule, and this is about the READ.
      {:ok, past} =
        past
        |> Ash.Changeset.for_update(:update, %{
          status: :soak,
          soak_until: DateTime.shift(DateTime.utc_now(), minute: -1)
        })
        |> Ash.update(authorize?: false)

      {:ok, _} =
        future
        |> Ash.Changeset.for_update(:update, %{
          status: :soak,
          soak_until: DateTime.shift(DateTime.utc_now(), day: 1)
        })
        |> Ash.update(authorize?: false)

      due = [authorize?: false] |> BacklogItem.soak_due!() |> Enum.map(& &1.id)

      assert past.id in due
      refute future.id in due
    end

    test "an open-ended soak never becomes due" do
      {:ok, item} = soak(ticket(), %{summary: "no end date"})
      refute item.id in ([authorize?: false] |> BacklogItem.soak_due!() |> Enum.map(& &1.id))
    end

    test "soak_due reports and graduates NOTHING" do
      # The read must never mutate. A soak ends when a human reads what it
      # observed and decides; auto-promoting an unexamined rule to paging is
      # worse than a late graduation.
      {:ok, item} =
        ticket()
        |> Ash.Changeset.for_update(:update, %{
          status: :soak,
          soak_until: DateTime.shift(DateTime.utc_now(), minute: -1)
        })
        |> Ash.update(authorize?: false)

      _ = BacklogItem.soak_due!(authorize?: false)

      reloaded = Ash.get!(BacklogItem, item.id, authorize?: false)
      assert reloaded.status == :soak
    end
  end
end

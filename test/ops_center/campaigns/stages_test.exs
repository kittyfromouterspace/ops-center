defmodule OpsCenter.Campaigns.StagesTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Campaigns.Stages

  describe "allowed transitions" do
    test "the happy path moves from draft to graduated" do
      assert {:ok, :proposed} =
               Stages.next(:draft, :proposed, %{
                 hypothesis: "more content",
                 project_slug: "example_app",
                 primary_metric_key: "blog_signups"
               })

      assert {:ok, :gated} = Stages.next(:proposed, :gated, %{approval_id: "appr-1"})
      assert {:ok, :gated} = Stages.next(:proposed, :gated, %{session_id: "sess-1"})

      assert {:ok, :ready} =
               Stages.next(:gated, :ready, %{
                 actor_class: :human,
                 approval: :approved,
                 payload_hash: "abc",
                 approved_payload_hash: "abc"
               })

      assert {:ok, :live} = Stages.next(:ready, :live, %{mode: :propose})
      assert {:ok, :observing} = Stages.next(:live, :observing, %{closed_buckets: 1})
      assert {:ok, :evaluating} = Stages.next(:observing, :evaluating, %{window_closed?: true})

      assert {:ok, :graduated} =
               Stages.next(:evaluating, :graduated, %{
                 actor_class: :human,
                 signals: [%{source_ref: "kpi-1"}]
               })
    end

    test "abandoned is terminal" do
      assert {:ok, :abandoned} = Stages.next(:live, :abandoned, %{})
      assert {:error, :invalid_transition} = Stages.next(:abandoned, :draft, %{})
      assert Stages.transitions(:graduated) == []
    end

    test "skipping stages is rejected" do
      assert {:error, :invalid_transition} = Stages.next(:draft, :live, %{})
      assert {:error, :invalid_stage} = Stages.next(:draft, :nonsense, %{})
    end
  end

  describe "entry gates" do
    test "draft needs the three planning fields" do
      assert {:error, {:missing_fields, [:project_slug, :primary_metric_key]}} =
               Stages.next(:draft, :proposed, %{hypothesis: "x"})
    end

    test "proposed needs an approval reference" do
      assert {:error, :approval_reference_required} = Stages.next(:proposed, :gated, %{})
    end

    test "gated needs a human, an approved decision and a matching payload hash" do
      base = %{approval: :approved, payload_hash: "a", approved_payload_hash: "a"}

      assert {:error, :human_approval_required} = Stages.next(:gated, :ready, base)

      assert {:error, :approval_not_granted} =
               Stages.next(
                 :gated,
                 :ready,
                 base |> Map.put(:actor_class, :human) |> Map.put(:approval, :denied)
               )

      assert {:error, :payload_hash_required} =
               Stages.next(:gated, :ready, %{actor_class: :human, approval: :approved})

      assert {:error, :payload_hash_mismatch} =
               Stages.next(
                 :gated,
                 :ready,
                 base |> Map.put(:actor_class, :human) |> Map.put(:payload_hash, "b")
               )
    end

    test "ready is blocked while mode is off" do
      assert {:error, :mode_off} = Stages.next(:ready, :live, %{mode: :off})
      assert {:ok, :live} = Stages.next(:ready, :live, %{mode: :authoritative})
    end

    test "observation needs closed buckets and a closed window" do
      assert {:error, :no_closed_bucket} = Stages.next(:live, :observing, %{})
      assert {:error, :observation_window_open} = Stages.next(:observing, :evaluating, %{})
    end

    test "graduation needs a human verdict with cited signals" do
      assert {:error, :human_verdict_required} =
               Stages.next(:evaluating, :graduated, %{signals: [1]})

      assert {:error, :signals_required} =
               Stages.next(:evaluating, :graduated, %{actor_class: :human})

      assert {:error, :invalid_transition} = Stages.next(:graduated, :evaluating, %{})
    end
  end

  describe "pause authority" do
    test "an agent may pause but only a human may resume or clear a block" do
      assert Stages.can_pause?(:agent)
      assert Stages.can_pause?(:human)
      refute Stages.can_pause?(:system)
      refute Stages.can_resume?(:agent)
      assert Stages.can_resume?(:human)
      refute Stages.can_unblock?(:agent)
      assert Stages.can_unblock?(:human)
    end
  end
end

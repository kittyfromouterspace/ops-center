defmodule OpsCenter.Insight.SituationNotifierTest do
  @moduledoc """
  B-2621 part 2: what a situation-based notifier would send (shadow): P1
  page (+24 h reminder), P2 once (again only when worse), P3/P4 daily digest,
  silent while in_flight / acked / investigating. Nothing is delivered.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationNotification
  alias OpsCenter.Insight.SituationNotifier

  @now ~U[2026-11-08 12:00:00Z]

  defp s(band, attrs \\ %{}), do: Map.merge(%{band: band, ownership: "unowned", status: :open}, attrs)

  defp last(kind, band, ago_s), do: %{kind: kind, band: band, inserted_at: DateTime.shift(@now, second: -ago_s)}

  describe "decide/3" do
    test "P1 pages once, again as a 24 h reminder; a P2 that worsens to P1 pages" do
      assert {:page, :new} = SituationNotifier.decide(s("P1"), nil, @now)
      assert :none = SituationNotifier.decide(s("P1"), last(:page, "P1", 3600), @now)

      assert {:page, :reminder} =
               SituationNotifier.decide(s("P1"), last(:page, "P1", 25 * 3600), @now)

      assert {:page, :worsened} = SituationNotifier.decide(s("P1"), last(:notify, "P2", 60), @now)
    end

    test "P2 notifies once; again only when it worsens from a digest band; never after a page" do
      assert {:notify, :new} = SituationNotifier.decide(s("P2"), nil, @now)
      assert :none = SituationNotifier.decide(s("P2"), last(:notify, "P2", 3 * 86_400), @now)

      assert {:notify, :worsened} =
               SituationNotifier.decide(s("P2"), last(:digest, "P3", 60), @now)

      assert :none = SituationNotifier.decide(s("P2"), last(:page, "P1", 60), @now)
    end

    test "P3/P4 go to one digest line per situation per UTC day" do
      assert {:digest, :daily} = SituationNotifier.decide(s("P3"), nil, @now)
      assert :none = SituationNotifier.decide(s("P4"), last(:digest, "P4", 3600), @now)

      assert {:digest, :daily} =
               SituationNotifier.decide(s("P3"), last(:digest, "P3", 13 * 3600), @now)
    end

    # B-64: a situation whose projects are all test environments never pages.
    test "a P1 capped at notify (all test projects) notifies once instead of paging" do
      capped = s("P1", %{max_route: :notify})
      assert {:notify, :new} = SituationNotifier.decide(capped, nil, @now)
      assert :none = SituationNotifier.decide(capped, last(:notify, "P1", 3600), @now)

      assert {:notify, :worsened} =
               SituationNotifier.decide(capped, last(:digest, "P3", 60), @now)

      assert {:page, :new} = SituationNotifier.decide(s("P1", %{max_route: :page}), nil, @now)
    end

    test "silent while someone is on it: in_flight, acked, or the owner investigating" do
      for owned <- [
            s("P1", %{ownership: "in_flight"}),
            s("P1", %{ownership: "acked"}),
            s("P1", %{status: :investigating})
          ] do
        assert :none = SituationNotifier.decide(owned, nil, @now)
      end
    end
  end

  describe "run/1 and the shadow report" do
    # B-2621 flip: prod config now sets :authoritative — pin the mode these
    # shadow-behaviour tests need instead of relying on the default.
    setup do
      Application.put_env(:ops_center, :situation_notifications, :shadow)
      on_exit(fn -> Application.delete_env(:ops_center, :situation_notifications) end)
      :ok
    end

    defp situation!(band, key, projects \\ [], entities \\ ["alert_type:patroni_member_unhealthy", "server:server5"]) do
      now = DateTime.utc_now()

      Situation.create!(
        %{
          key: key,
          status: :open,
          rule: "single",
          rules: ["single"],
          members: [],
          member_count: 1,
          entities: entities,
          root_entities: ["server:server5"],
          projects: projects,
          blast_radius: 0,
          evidence: [],
          first_seen_at: now,
          last_seen_at: now,
          score: 60,
          band: band,
          scorer_version: 4,
          title: "server5 raft wedge"
        },
        authorize?: false
      )
    end

    test "logs each would-send once, as shadow, and remembers it on the next pass" do
      situation!("P1", "k-p1-#{System.unique_integer([:positive])}")
      situation!("P3", "k-p3-#{System.unique_integer([:positive])}")

      assert SituationNotifier.run() == 2
      assert SituationNotifier.run() == 0

      rows = Ash.read!(SituationNotification, authorize?: false)

      assert rows |> Enum.map(&{&1.kind, &1.mode}) |> Enum.sort() == [
               {:digest, :shadow},
               {:page, :shadow}
             ]

      assert Enum.all?(rows, &("server:server5" in &1.entities))
    end

    test "B-64: a P1 on test projects only is logged as notify; with a live project it pages" do
      t = OpsCenter.Factory.create!(:project, %{environment: :test})
      l = OpsCenter.Factory.create!(:project, %{environment: :live})

      test_key = "k-test-#{System.unique_integer([:positive])}"
      mixed_key = "k-mixed-#{System.unique_integer([:positive])}"

      situation!("P1", test_key, [t.slug])
      situation!("P1", mixed_key, [t.slug, l.slug])

      SituationNotifier.run()

      kinds =
        SituationNotification
        |> Ash.read!(authorize?: false)
        |> Map.new(&{&1.situation_key, &1.kind})

      assert kinds[test_key] == :notify
      assert kinds[mixed_key] == :page
    end

    test "B-64: a P1 total outage of a test project still pages" do
      t = OpsCenter.Factory.create!(:project, %{environment: :test})
      key = "k-test-outage-#{System.unique_integer([:positive])}"
      situation!("P1", key, [t.slug], ["alert_type:all_replicas_down", "project:#{t.slug}"])

      SituationNotifier.run()

      kinds =
        SituationNotification
        |> Ash.read!(authorize?: false)
        |> Map.new(&{&1.situation_key, &1.kind})

      assert kinds[key] == :page
    end

    test ":off writes nothing" do
      situation!("P1", "k-off-#{System.unique_integer([:positive])}")
      Application.put_env(:ops_center, :situation_notifications, :off)
      on_exit(fn -> Application.delete_env(:ops_center, :situation_notifications) end)
      assert SituationNotifier.run() == 0
    end

    test "per_day counts the digest as one message; incidents compare both paths" do
      day = fn h -> DateTime.shift(~U[2026-11-08 00:00:00Z], hour: h) end

      rows = [
        %{kind: :page, inserted_at: day.(5), entities: ["server:server5", "error:enospc"]},
        %{kind: :digest, inserted_at: day.(6), entities: ["project:blog"]},
        %{kind: :digest, inserted_at: day.(7), entities: ["project:ops_center"]}
      ]

      sent =
        for h <- [5, 5, 6],
            do: %{
              sent_at: day.(h),
              entities: ["alert_type:host_storage_pressure", "server:server5"]
            }

      assert %{
               "2026-11-08" => %{alert_path_sent: 3, situation_path: 2, pages: 1, digest_lines: 2}
             } =
               SituationNotifier.per_day(rows, sent)

      inc = %{
        name: "wedge",
        start: day.(4),
        stop: day.(7),
        match: [["server:server5", "error:enospc"]]
      }

      assert %{verdict: :situation_path_only} =
               SituationNotifier.compare_incident(inc, rows, sent)

      both = %{inc | match: [["server:server5"]]}
      assert %{verdict: :both} = SituationNotifier.compare_incident(both, rows, sent)
    end
  end

  # B-2621 switch: `:authoritative` DELIVERS.
  describe "authoritative mode" do
    setup do
      Application.put_env(:ops_center, :situation_notifications, :authoritative)
      on_exit(fn -> Application.delete_env(:ops_center, :situation_notifications) end)
      :ok
    end

    test "records live rows, stamps delivered_at on pages/notifies, and remembers them" do
      situation!("P1", "k-live-p1-#{System.unique_integer([:positive])}")
      situation!("P2", "k-live-p2-#{System.unique_integer([:positive])}")
      situation!("P3", "k-live-p3-#{System.unique_integer([:positive])}")

      assert SituationNotifier.run() == 3
      assert SituationNotifier.run() == 0

      rows = Ash.read!(SituationNotification, authorize?: false)

      p1 = Enum.find(rows, &(&1.kind == :page))
      p2 = Enum.find(rows, &(&1.kind == :notify))
      p3 = Enum.find(rows, &(&1.kind == :digest))

      assert p1.mode == :live
      assert p2.mode == :live
      # A page/notify is handed to the delivery channels at decision time.
      assert %DateTime{} = p1.delivered_at
      assert %DateTime{} = p2.delivered_at
      # A digest line waits for the daily digest job.
      assert is_nil(p3.delivered_at)
      assert p3.mode == :live
    end

    test "a digest line is remembered for the UTC day; the next day re-records it" do
      key = "k-live-dg-#{System.unique_integer([:positive])}"
      situation!("P4", key)
      now = DateTime.utc_now()

      assert SituationNotifier.run(now) == 1
      # Same UTC day: the digest row is the memory, nothing more to send.
      assert SituationNotifier.run(now) == 0
      # The next UTC day: a fresh digest line (delivered by the next daily job).
      assert SituationNotifier.run(DateTime.shift(now, day: 1)) == 1
      assert Enum.count(Ash.read!(SituationNotification, authorize?: false)) == 2
    end

    test "the daily digest job delivers live digest lines in one message and stamps them" do
      alias OpsCenter.Jobs.SituationDigest

      # A shadow row is never delivered — the job must not touch it.
      Application.delete_env(:ops_center, :situation_notifications)
      shadow_key = "k-dg-shadow-#{System.unique_integer([:positive])}"
      situation!("P3", shadow_key)
      SituationNotifier.run()
      assert {false, 0} = SituationDigest.run()

      # A live row is found — but with no webhook configured the send is a
      # :skip, so the row stays undelivered for the next run to retry.
      Application.put_env(:ops_center, :situation_notifications, :authoritative)
      live_key = "k-dg-live-#{System.unique_integer([:positive])}"
      situation!("P3", live_key)
      SituationNotifier.run()

      assert {false, 1} = SituationDigest.run()

      rows = Ash.read!(SituationNotification, authorize?: false)
      live = Enum.find(rows, &(&1.situation_key == live_key))
      assert live.mode == :live
      assert is_nil(live.delivered_at)
    end
  end
end

defmodule OpsCenter.Insight.EdgeScanBurstTest do
  @moduledoc """
  B-2768 — the first night of live notifications found two regressions:

  1. The hourly edge_scan signal minted a NEW situation per signal, so the
     notifier's notify-once memory (keyed on situation key) never engaged —
     29 delivered notifies in 16h for two IPs.
  2. The 06:15 digest crashed on mark_delivered's expr (fixed in
     situation_notification.ex; the send-path test lives here).
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationNotification
  alias OpsCenter.Jobs.SituationDigest

  require Ash.Query

  defp edge_scan(ip, at, ref_suffix) do
    %{
      kind: :security,
      source_ref: "security:edge_scan:#{ip}:#{ref_suffix}",
      entities: ["source_ip:#{ip}", "edge:scan", "project:blog"],
      facts: %{
        "source" => "edge",
        "rule" => "edge_scan",
        "severity" => "warning",
        "message" => "79 4xx from #{ip}",
        "source_ip" => ip,
        "standalone" => true
      },
      observed_at: at,
      metadata: %{}
    }
  end

  test "an IP's hourly edge rescans correlate into ONE situation rooted at the IP" do
    # Three hourly rescans of the same IP (the overnight pattern).
    # A different IP: two rescans → its own burst.
    observations =
      Enum.map(
        [
          edge_scan("104.22.56.217", ~U[2026-11-15 01:13:00Z], "a"),
          edge_scan("104.22.56.217", ~U[2026-11-15 02:13:00Z], "b"),
          edge_scan("104.22.56.217", ~U[2026-11-15 03:13:00Z], "c"),
          edge_scan("104.22.56.216", ~U[2026-11-15 01:40:00Z], "d"),
          edge_scan("104.22.56.216", ~U[2026-11-15 02:40:00Z], "e")
        ],
        &Correlator.security_observation/1
      )

    situations = Correlator.correlate(observations, EntityGraph.empty(), [])

    bursts = Enum.filter(situations, &(&1.rule == "edge_scan_burst"))

    assert length(bursts) == 2

    keys = MapSet.new(Enum.map(bursts, & &1.key))

    assert keys ==
             MapSet.new([
               "edge_scan_burst:source_ip:104.22.56.217",
               "edge_scan_burst:source_ip:104.22.56.216"
             ])

    # All three rescans of one IP are members of ITS situation.
    big = Enum.find(bursts, &(&1.key == "edge_scan_burst:source_ip:104.22.56.217"))
    assert length(big.members) == 3
  end

  test "mark_delivered stamps delivered_at (the digest send path, B-2768 regression)" do
    {:ok, row} =
      SituationNotification.create(
        %{
          situation_id: Ecto.UUID.generate(),
          situation_key: "k-digest-regression",
          kind: :digest,
          reason: :daily,
          band: "P3",
          ownership: "unowned",
          entities: [],
          mode: :live
        },
        authorize?: false
      )

    updated = Ash.update!(row, %{}, action: :mark_delivered, authorize?: false)

    assert %DateTime{} = updated.delivered_at
  end

  test "the digest job marks rows it delivers (end-to-end through run/0)" do
    alias OpsCenter.Insight.SituationNotifier

    # Authoritative mode + a stubbed webhook so notify_situation_digest sends.
    Application.put_env(:ops_center, :situation_notifications, :authoritative)
    Application.put_env(:ops_center, :discord_webhook_url, "http://127.0.0.1:1/hook")

    on_exit(fn ->
      Application.delete_env(:ops_center, :situation_notifications)
      Application.delete_env(:ops_center, :discord_webhook_url)
    end)

    key = "k-digest-send-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    Situation.create!(
      %{
        key: key,
        status: :open,
        rule: "single",
        rules: ["single"],
        members: [],
        member_count: 1,
        entities: ["server:serverX"],
        root_entities: ["server:serverX"],
        projects: [],
        blast_radius: 0,
        evidence: [],
        first_seen_at: now,
        last_seen_at: now,
        score: 10,
        band: "P3",
        scorer_version: 5,
        title: "digest send fixture"
      },
      authorize?: false
    )

    SituationNotifier.run(now)

    assert {sent?, 1} = SituationDigest.run()
    assert sent?, "the digest should have sent (webhook configured)"

    {:ok, [row]} =
      SituationNotification
      |> Ash.Query.filter(situation_key == ^key and kind == :digest)
      |> Ash.read(authorize?: false)

    # The B-2768 bug: mark_delivered crashed on the literal expr — the row
    # would stay nil here.
    assert %DateTime{} = row.delivered_at
  end
end

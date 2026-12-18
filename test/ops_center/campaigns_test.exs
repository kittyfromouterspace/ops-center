defmodule OpsCenter.CampaignsTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Campaigns
  alias OpsCenter.Campaigns.Stages
  alias OpsCenter.Domain.Campaign
  alias OpsCenter.Domain.CampaignActivity
  alias OpsCenter.Domain.CampaignEvent

  defp campaign(attrs \\ %{}) do
    OpsCenter.Factory.build(:campaign, attrs)
  end

  describe "create and read" do
    test "creating a campaign writes one filed activity row" do
      assert {:ok, %Campaign{slug: slug, stage: :draft, mode: :off} = created} =
               Campaigns.create_campaign(campaign())

      assert Campaigns.get_campaign!(created.id).slug == slug

      activities = CampaignActivity.for_campaign!(created.id, authorize?: false)
      assert [%{action: :filed, from_stage: nil, to_stage: :draft}] = activities
    end

    test "campaign-less reads do not include retired campaigns" do
      assert {:ok, %Campaign{} = created} = Campaigns.create_campaign(campaign())
      assert Enum.any?(Campaigns.list_campaigns(), &(&1.id == created.id))

      Ash.update!(created, %{deleted_at: DateTime.utc_now()}, authorize?: false, action: :update)
      refute Enum.any?(Campaigns.list_campaigns(), &(&1.id == created.id))
    end
  end

  describe "stage transitions" do
    setup do
      {:ok, campaign} = Campaigns.create_campaign(campaign())
      %{campaign: campaign}
    end

    test "advance validates, persists the stage and appends an activity row", %{campaign: c} do
      assert {:ok, proposed} =
               Campaigns.advance(c, :proposed, %{
                 hypothesis: c.hypothesis,
                 project_slug: c.project_slug,
                 primary_metric_key: c.primary_metric_key,
                 actor_class: :agent
               })

      assert proposed.stage == :proposed
      assert proposed.stage_entered_at

      activities = CampaignActivity.for_campaign!(c.id, authorize?: false)

      assert [
               %CampaignActivity{action: :stage_changed, from_stage: :draft, to_stage: :proposed},
               _
             ] = activities
    end

    test "an invalid transition leaves the campaign unchanged", %{campaign: c} do
      assert {:error, :invalid_transition} = Campaigns.advance(c, :live, %{})
      assert Campaigns.get_campaign!(c.id).stage == :draft
      assert c.id |> CampaignActivity.for_campaign!(authorize?: false) |> length() == 1
    end

    test "pause is agent-allowed, resume is human-only", %{campaign: c} do
      assert {:ok, paused} = Campaigns.pause(c, :agent, "waiting on legal sign-off")
      assert paused.paused
      assert paused.paused_at
      assert {:error, :human_resume_required} = Campaigns.resume(paused, :agent)
      assert {:ok, resumed} = Campaigns.resume(paused, :human)
      refute resumed.paused
      assert is_nil(resumed.paused_at)
    end

    test "a verdict records the cited signals", %{campaign: c} do
      assert {:ok, activity} =
               Campaigns.record_verdict(c, :human, "scale it", [%{source_ref: "kpi-1"}])

      assert activity.action == :verdict
      assert activity.metadata["signals"] == [%{"source_ref" => "kpi-1"}]
      assert {:error, :human_verdict_required} = Campaigns.record_verdict(c, :agent, "nope", [])
    end
  end

  describe "event envelope" do
    setup do
      {:ok, campaign} = Campaigns.create_campaign(campaign())
      %{campaign: campaign}
    end

    defp event(campaign, ref, extra \\ %{}) do
      Map.merge(
        %{
          campaign_id: campaign.id,
          source: :app_metrics,
          source_ref: ref,
          project_slug: "example_app",
          bucket: DateTime.truncate(DateTime.utc_now(), :second),
          grain: :minute5,
          class: :human,
          metric_key: "blog_signups",
          value: Decimal.new("2"),
          value_kind: :count,
          trust: :first_party
        },
        extra
      )
    end

    test "redelivery of the same source_ref is a no-op", %{campaign: c} do
      assert {:ok, _} = Campaigns.emit_event(event(c, "bucket-1"))
      assert {:ok, _} = Campaigns.emit_event(event(c, "bucket-1"))

      events = CampaignEvent.for_campaign!(c.id, authorize?: false)
      assert length(events) == 1
    end

    test "vendor-reported events carry their trust label", %{campaign: c} do
      assert {:ok, event} =
               Campaigns.emit_event(
                 event(c, "linkedin-1", %{
                   source: :linkedin,
                   trust: :vendor_reported,
                   external_platform: "linkedin"
                 })
               )

      assert event.trust == :vendor_reported
    end

    test "identity fields never enter the stored payload", %{campaign: c} do
      assert {:ok, event} =
               Campaigns.emit_event(
                 event(c, "payload-1", %{
                   payload: %{
                     "ip" => "203.0.113.9",
                     user_agent: "curl/8",
                     nested: %{"user_id" => 42, "ok" => true}
                   }
                 })
               )

      refute Map.has_key?(event.payload, "ip")
      refute Map.has_key?(event.payload, :user_agent)
      assert event.payload["nested"] == %{"ok" => true}
    end

    test "timeline merges activities and events newest first", %{campaign: c} do
      assert {:ok, _} = Campaigns.emit_event(event(c, "timeline-1"))

      timeline = Campaigns.timeline(c.id)
      assert Enum.any?(timeline, &(&1.kind == :activity))
      assert Enum.any?(timeline, &(&1.kind == :event))

      dates = Enum.map(timeline, & &1.inserted_at)
      assert dates == Enum.sort(dates, :desc)
    end
  end

  test "stage list stays in sync with the plan" do
    assert Stages.transitions(:draft) == [:proposed, :abandoned]
    assert length(Campaign.stages()) == 9
  end
end

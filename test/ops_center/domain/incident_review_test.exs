defmodule OpsCenter.Domain.IncidentReviewTest do
  @moduledoc """
  `record_incident_review` — the write side of the series queue (2026-12-10).

  The prose is the model's; every gate around it is the harness's. These tests
  pin the gates: stale groups, one anchor per series, one open review per
  series, the template contract, the follow-up taxonomy, and the three writes
  (publish, shadow, dismiss) — all of which must also collapse siblings.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Domain.IncidentReview
  alias OpsCenter.Factory
  alias OpsCenter.Incidents
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query

  @series "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh|server6"
  @other_series "Elixir.OpsCenter.Monitoring.Rules.HostSwapHigh|server6"
  @t0 ~U[2026-12-01 10:00:00Z]

  @markdown """
  # 2026-12-01 — Meilisearch memory pressure on server6

  **Status:** resolved
  **User impact:** none observed; search stayed available.
  **Duration:** 4 minutes
  **Manifest items:** meili-sharded-serving
  **Playbook rules touched:** M8

  ## Summary

  Meilisearch reclaimed page cache under MemoryHigh and the rule resolved.

  ## Timeline

  - 10:00 the alert fired
  - 10:04 the alert resolved

  ## Root cause

  The rule measured reclaimable page cache as pressure.

  ## Contributing factors

  MemoryHigh was pinned with no headroom.

  ## What we changed

  Documented the measurement gap.

  ## What we learned

  A threshold that fires on reclaimable memory trains responders to ignore it.

  ## Follow-ups

  Retire or re-gate the rule on anonymous memory.
  """

  defp alert(attrs \\ %{}), do: Factory.create!(:alert, attrs)

  # Most Gate B tests publish directly; seed a clean 10-review streak
  # (agent-authored shadow reviews a different human published unedited) so
  # the server-side gate is open. The gate-closed test breaks the streak.
  setup do
    seed_gate_b_streak()
    :ok
  end

  defp scribe_user do
    {:ok, user} =
      User
      |> Ash.Query.filter(email == "scribe@agent.local")
      |> Ash.read_one(authorize?: false)

    user
  end

  defp seed_gate_b_streak do
    scribe = scribe_user()
    human = Factory.create!(:user)

    for i <- 1..10 do
      series =
        "Elixir.OpsCenter.Monitoring.Rules.GateSeed#{i}|gate#{System.unique_integer([:positive])}"

      primary = draft(alert(), series, @t0)

      {:ok, shadowed, _siblings} =
        Incidents.shadow_review(primary, @markdown, %{id: scribe.id, kind: :agent})

      {:ok, _published, _siblings} =
        Incidents.publish(shadowed, @markdown, %{
          id: scribe.id,
          kind: :agent,
          publisher_id: human.id
        })
    end

    :ok
  end

  defp draft(alert, series_key, opened_at, attrs \\ %{}) do
    [rule_module, scope_key] = String.split(series_key, "|", parts: 2)

    base = %{
      alert_id: alert.id,
      opened_at: opened_at,
      resolved_at: DateTime.shift(opened_at, minute: 1),
      mttr_seconds: 60,
      rule_module: rule_module,
      scope_key: scope_key,
      series_key: series_key,
      severity_peak: :warning,
      draft_markdown: "# Incident\n\n## Timeline\n\n- boot",
      project_id: alert.project_id,
      category: :capacity
    }

    {:ok, incident} = Incident.create(Map.merge(base, attrs), authorize?: false)
    incident
  end

  defp publish!(incident) do
    {:ok, published} =
      Incident.update(
        incident,
        %{
          status: :published,
          published_at: DateTime.utc_now(),
          reviewed_at: DateTime.utc_now(),
          reviewed_by_kind: :human
        },
        authorize?: false
      )

    published
  end

  defp follow_up(attrs \\ %{}) do
    Map.merge(
      %{
        kind: "detection",
        title: "Re-gate MeilisearchMemoryHigh on MemAvailable",
        acceptance: "The rule fires at most twice a week for a month with no user impact."
      },
      attrs
    )
  end

  defp record(args) do
    IncidentReview
    |> Ash.ActionInput.for_action(:record, Map.new(args), authorize?: false)
    |> Ash.run_action()
  end

  defp base_args(primary, attrs \\ %{}) do
    Map.merge(
      %{
        series_key: primary.series_key,
        primary_incident_id: primary.id,
        expected_draft_count: 1,
        outcome: "incident",
        markdown: @markdown,
        follow_ups: [follow_up()]
      },
      attrs
    )
  end

  defp incident!(id), do: Ash.get!(Incident, id, authorize?: false)

  describe "publish (Gate B)" do
    test "publishes the primary, stamps the agent author, and files follow-ups" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, result} =
               record(
                 base_args(primary, %{
                   publish: true,
                   follow_ups: [
                     follow_up(),
                     follow_up(%{
                       kind: "environment",
                       title: "Add 4G MemoryHigh headroom and a 2G swapfile on server6",
                       acceptance: "server6 runs a week without MemoryHigh reclaim.",
                       repo: "should_be_ignored"
                     })
                   ]
                 })
               )

      assert result["status"] == "published"
      assert result["series_key"] == @series
      assert result["incident_id"] == primary.id
      assert result["reviewed_by_kind"] == "agent"
      assert result["published_at"]
      assert result["siblings_discarded"] == 0
      assert result["deduplicated"] == false
      assert length(result["follow_ups"]) == 2

      published = incident!(primary.id)
      assert published.status == :published
      assert published.reviewed_by_kind == :agent
      assert published.reviewed_at
      assert published.published_at
      assert published.draft_markdown =~ "## Root cause"
      assert published.draft_markdown =~ "**Filed:**"
      assert length(published.follow_up_numbers) == 2

      # The environment follow-up is deliberately NOT coder-dispatchable.
      [detection_number, environment_number] = published.follow_up_numbers

      assert {:ok, detection} = BacklogItem.by_number(detection_number, authorize?: false)
      assert detection.family == "ops-incident-followups"
      assert detection.repo == "ops_center"
      assert detection.complexity == 2
      assert detection.impact == 4

      # Source keys carry a short title hash past the slug so titles that
      # differ only after truncation cannot collide into one ticket.
      assert detection.source =~
               "incident:#{primary.id}:detection:re-gate-meilisearchmemoryhigh-on-memavailable-"

      assert {:ok, environment} = BacklogItem.by_number(environment_number, authorize?: false)
      assert environment.repo == nil
      assert environment.complexity == 3
    end

    test "collapses every other live draft in the series onto the published one" do
      a = alert()
      t1 = @t0
      t2 = DateTime.shift(@t0, hour: 1)
      older = draft(a, @series, t1)
      newest = draft(a, @series, t2)

      assert {:ok, result} =
               record(base_args(newest, %{expected_draft_count: 2, publish: true}))

      assert result["siblings_discarded"] == 1

      refreshed = incident!(older.id)
      assert refreshed.status == :discarded
      assert refreshed.discarded_reason == "superseded"
      assert refreshed.superseded_by_id == newest.id

      # One story: the series is anchored by the published row.
      assert {:ok, anchor} = Incidents.anchor(@series)
      assert anchor.id == newest.id
    end

    test "a retry is idempotent for follow-ups and does not re-collapse" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, first} = record(base_args(primary, %{publish: false}))
      assert [number] = Enum.map(first["follow_ups"], & &1["number"])

      assert {:ok, second} = record(base_args(primary, %{publish: false}))
      assert [filed] = second["follow_ups"]
      assert filed["number"] == number
      assert filed["deduplicated"]
      assert second["siblings_discarded"] == 0

      assert {:ok, items} =
               BacklogItem
               |> Ash.Query.filter(
                 family == "ops-incident-followups" and
                   contains(source, ^"incident:#{primary.id}:")
               )
               |> Ash.read(authorize?: false)

      assert length(items) == 1
    end
  end

  describe "shadow review (Gate A)" do
    test "writes the same body and follow-ups but leaves the row a draft" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, result} = record(base_args(primary))

      assert result["status"] == "draft"
      assert result["published_at"] == nil
      assert result["reviewed_by_kind"] == "agent"

      reviewed = incident!(primary.id)
      assert reviewed.status == :draft
      assert reviewed.published_at == nil
      assert reviewed.reviewed_by_kind == :agent
      assert reviewed.reviewed_at
      assert reviewed.draft_markdown =~ "## Root cause"
      assert reviewed.follow_up_numbers != []

      # Not an anchor yet: the queue still sees an unwritten series.
      assert :none = Incidents.anchor(@series)
    end
  end

  describe "dismiss (no_incident)" do
    test "at Gate A it lands as a pending dismissal, not a permanent anchor" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, result} =
               record(
                 base_args(primary, %{
                   outcome: "no_incident",
                   markdown: nil,
                   dismiss_reason: "fired on reclaimable page cache with no user impact",
                   follow_ups: [follow_up()]
                 })
               )

      assert result["status"] == "draft"
      assert result["follow_ups"] != []

      pending = incident!(primary.id)
      assert pending.status == :draft

      assert pending.discarded_reason ==
               "no incident: fired on reclaimable page cache with no user impact"

      assert pending.draft_markdown =~ "## Timeline"
      assert :none = Incidents.anchor(@series)
    end

    test "with publish=true (Gate B open) it discards the series as an anchor" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, result} =
               record(
                 base_args(primary, %{
                   outcome: "no_incident",
                   markdown: nil,
                   publish: true,
                   dismiss_reason: "fired on reclaimable page cache with no user impact",
                   follow_ups: [follow_up()]
                 })
               )

      assert result["status"] == "discarded"
      assert result["follow_ups"] != []

      dismissed = incident!(primary.id)
      assert dismissed.status == :discarded

      assert dismissed.discarded_reason ==
               "no incident: fired on reclaimable page cache with no user impact"

      assert dismissed.draft_markdown =~ "## Timeline"

      assert {:ok, anchor} = Incidents.anchor(@series)
      assert anchor.id == primary.id
    end

    test "refuses a dismissal with no follow-up" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(
                 base_args(primary, %{
                   outcome: "no_incident",
                   markdown: nil,
                   dismiss_reason: "no impact",
                   follow_ups: []
                 })
               )

      assert error_message(error) =~ "needs at least one follow-up"
    end
  end

  describe "series guards" do
    test "refuses a stale draft count instead of publishing onto a changed group" do
      a = alert()
      primary = draft(a, @series, @t0)
      draft(a, @series, DateTime.shift(@t0, hour: 1))

      assert {:ok, before} =
               BacklogItem
               |> Ash.Query.filter(family == "ops-incident-followups")
               |> Ash.read(authorize?: false)
               |> then(fn {:ok, rows} -> {:ok, length(rows)} end)

      assert {:error, error} = record(base_args(primary, %{expected_draft_count: 1}))
      assert error_message(error) =~ "stale_group"
      assert error_message(error) =~ "2 live drafts"

      # And nothing was filed as a side effect of the refused write.
      assert {:ok, after_count} =
               BacklogItem
               |> Ash.Query.filter(family == "ops-incident-followups")
               |> Ash.read(authorize?: false)
               |> then(fn {:ok, rows} -> {:ok, length(rows)} end)

      assert after_count == before
    end

    test "refuses a primary from another series" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(base_args(primary, %{series_key: @other_series}))

      assert error_message(error) =~ "belongs to"
    end

    test "refuses a primary that is not a draft" do
      primary = publish!(draft(alert(), @series, @t0))

      assert {:error, error} = record(base_args(primary))
      assert error_message(error) =~ "not a draft"
    end

    test "refuses a series that already has an anchor" do
      anchor = publish!(draft(alert(), @series, @t0))
      # A legacy draft left behind by an older publish path: the queue may show
      # it, but it must never become a second story.
      live = draft(alert(), @series, DateTime.shift(@t0, hour: 1))

      assert {:error, error} =
               record(base_args(live, %{expected_draft_count: 1, publish: true}))

      assert error_message(error) =~ "already has an anchor"
      assert error_message(error) =~ anchor.id

      # The live draft is untouched.
      assert incident!(live.id).status == :draft
    end

    test "refuses to overwrite another agent's pending review" do
      a = alert()
      older = draft(a, @series, @t0)

      assert {:ok, _} = record(base_args(older))

      # A later episode arrives after the shadow review: two live drafts now,
      # the older one already authored. Reviewing the new one must not silently
      # bury the pending write-up.
      newest = draft(a, @series, DateTime.shift(@t0, hour: 1))

      assert {:error, error} =
               record(base_args(newest, %{expected_draft_count: 2}))

      assert error_message(error) =~ "one open review per series"
      assert error_message(error) =~ older.id
    end
  end

  describe "template contract" do
    test "requires every H2 section" do
      primary = draft(alert(), @series, @t0)

      markdown =
        String.replace(
          @markdown,
          "## Contributing factors\n\nMemoryHigh was pinned with no headroom.\n",
          ""
        )

      assert {:error, error} = record(base_args(primary, %{markdown: markdown}))
      assert error_message(error) =~ "missing ## Contributing factors"
    end

    test "requires the frontmatter lines" do
      primary = draft(alert(), @series, @t0)
      markdown = String.replace(@markdown, "**Duration:** 4 minutes\n", "")

      assert {:error, error} = record(base_args(primary, %{markdown: markdown}))
      assert error_message(error) =~ "**Duration:**"
    end

    test "rejects the blameless-phrase blocklist" do
      primary = draft(alert(), @series, @t0)
      markdown = String.replace(@markdown, "The rule measured", "Human error: the rule measured")

      assert {:error, error} = record(base_args(primary, %{markdown: markdown}))
      assert error_message(error) =~ "banned blameless phrases"
      assert error_message(error) =~ "human error"
    end

    test "caps the body at 20 KB" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(base_args(primary, %{markdown: String.duplicate("a", 20_500)}))

      assert error_message(error) =~ "cap is 20480"
    end

    test "requires markdown for outcome=incident" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} = record(base_args(primary, %{markdown: "  "}))
      assert error_message(error) =~ "markdown is required"
    end

    test "rejects an unknown outcome" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} = record(base_args(primary, %{outcome: "maybe"}))
      assert error_message(error) =~ "outcome must be"
    end
  end

  describe "Gate B server-side bar (2026-12-12)" do
    test "refuses direct publish when the clean streak is broken, shadow still works" do
      # Newest published row is human-authored (the publish!/1 helper), which
      # breaks the consecutive-clean streak the setup seeded. Future-date it
      # so the streak ordering never depends on timestamp ties.
      breaker = publish!(draft(alert(), @other_series, @t0))

      {:ok, _breaker} =
        Incident.update(
          breaker,
          %{published_at: DateTime.shift(DateTime.utc_now(), day: 1)},
          authorize?: false
        )

      primary = draft(alert(), @series, @t0)

      assert {:error, error} = record(base_args(primary, %{publish: true}))
      assert error_message(error) =~ "Gate B is not open"

      assert Incident |> Ash.get!(primary.id, authorize?: false) |> Map.get(:status) == :draft
      assert {:ok, _shadow} = record(base_args(primary, %{publish: false}))
    end

    test "gate_b_status counts the seeded clean streak as open" do
      status = Incidents.gate_b_status()
      assert status.clean_count >= 10
      assert status.open?
    end
  end

  describe "hardening: validation and taxonomy edges (2026-12-12)" do
    test "CRLF markdown validates (structural checks normalize newlines)" do
      primary = draft(alert(), @series, @t0)
      crlf = String.replace(@markdown, "\n", "\r\n")

      assert {:ok, result} = record(base_args(primary, %{markdown: crlf}))
      assert result["status"] == "draft"
    end

    test "a section heading quoted only inside a code fence does not count" do
      primary = draft(alert(), @series, @t0)

      fenced =
        String.replace(@markdown, "## Timeline", "```\n## Timeline\n```", global: false)

      assert {:error, error} = record(base_args(primary, %{markdown: fenced}))
      assert error_message(error) =~ "missing ## Timeline"
    end

    test "secret-looking markdown is refused" do
      primary = draft(alert(), @series, @t0)
      secret = @markdown <> "\napi_token = \"supersecretvalue\"\n"

      assert {:error, error} = record(base_args(primary, %{markdown: secret}))
      assert error_message(error) =~ "secret"
      assert {:ok, _} = Ash.get(Incident, primary.id, authorize?: false)
    end

    test "duplicate follow-ups in one request are filed once" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, result} =
               record(base_args(primary, %{follow_ups: [follow_up(), follow_up()]}))

      assert [filed] = result["follow_ups"]
      assert filed["number"]
    end

    test "titles differing only past the slug truncation still file separately" do
      primary = draft(alert(), @series, @t0)
      prefix = String.duplicate("raise the ", 8)

      follow_ups = [
        follow_up(%{title: prefix <> "anon-memory gate for the rule"}),
        follow_up(%{title: prefix <> "anon-memory gate for the tuner"})
      ]

      assert {:ok, result} = record(base_args(primary, %{follow_ups: follow_ups}))
      assert [a, b] = result["follow_ups"]
      assert a["number"] != b["number"]
      refute a["deduplicated"]
      refute b["deduplicated"]
    end

    test "a superseded ticket cannot be cited as an existing follow-up" do
      assert {:ok, existing} =
               Factory.create_ticket(
                 %{number: "B-8102", title: "Old approach", family: "ops_incident_test"},
                 authorize?: false
               )

      _superseded =
        Ash.update!(existing, %{superseded_by: "B-8103"},
          action: :supersede,
          authorize?: false
        )

      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(base_args(primary, %{follow_ups: [follow_up(%{existing_number: "B-8102"})]}))

      assert error_message(error) =~ "superseded"
    end

    test "citing an existing ticket does not require a repo even for code_fix" do
      assert {:ok, _existing} =
               Factory.create_ticket(
                 %{number: "B-8104", title: "Do the thing", family: "ops_incident_test"},
                 authorize?: false
               )

      primary = draft(alert(), @series, @t0)

      assert {:ok, result} =
               record(
                 base_args(primary, %{
                   follow_ups: [
                     follow_up(%{kind: "code_fix", existing_number: "B-8104", repo: nil})
                   ]
                 })
               )

      assert [%{"number" => "B-8104", "existing" => true}] = result["follow_ups"]
    end

    test "a non-slug repo string is refused" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(
                 base_args(primary, %{
                   follow_ups: [follow_up(%{kind: "code_fix", repo: "../../etc/passwd"})]
                 })
               )

      assert error_message(error) =~ "plain project slug"
    end
  end

  describe "follow-up taxonomy" do
    test "requires code_fix to name a repo" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(base_args(primary, %{follow_ups: [follow_up(%{kind: "code_fix"})]}))

      assert error_message(error) =~ "code_fix requires repo"
    end

    test "rejects an unknown kind" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(base_args(primary, %{follow_ups: [follow_up(%{kind: "vibes"})]}))

      assert error_message(error) =~ "kind must be one of"
    end

    test "caps the list at four" do
      primary = draft(alert(), @series, @t0)
      follow_ups = for n <- 1..5, do: follow_up(%{title: "Follow-up #{n}"})

      assert {:error, error} = record(base_args(primary, %{follow_ups: follow_ups}))
      assert error_message(error) =~ "at most 4 follow-ups"
    end

    test "cites an existing open ticket instead of filing a duplicate" do
      assert {:ok, _existing} =
               Factory.create_ticket(
                 %{number: "B-8101", title: "Retire the rule", family: "ops_incident_test"},
                 authorize?: false
               )

      primary = draft(alert(), @series, @t0)

      assert {:ok, result} =
               record(
                 base_args(primary, %{
                   follow_ups: [follow_up(%{existing_number: "b-8101"})]
                 })
               )

      assert [filed] = result["follow_ups"]
      assert filed["number"] == "B-8101"
      assert filed["existing"]
    end

    test "rejects a cited ticket that does not exist" do
      primary = draft(alert(), @series, @t0)

      assert {:error, error} =
               record(
                 base_args(primary, %{
                   follow_ups: [follow_up(%{existing_number: "B-99999"})]
                 })
               )

      assert error_message(error) =~ "does not name a backlog ticket"
    end
  end

  describe "policy and attribution" do
    test "requires an authenticated actor" do
      primary = draft(alert(), @series, @t0)

      assert {:error, %Ash.Error.Forbidden{}} =
               IncidentReview
               |> Ash.ActionInput.for_action(:record, Map.new(base_args(primary)))
               |> Ash.run_action()
    end

    test "a mission-scoped actor cannot record reviews" do
      primary = draft(alert(), @series, @t0)

      mission =
        :user
        |> Factory.create!()
        |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
        |> Ash.update!()

      assert {:error, error} =
               IncidentReview
               |> Ash.ActionInput.for_action(:record, Map.new(base_args(primary)), actor: mission)
               |> Ash.run_action(actor: mission)

      assert inspect(error) =~ "Forbidden"
    end

    test "attributes the review to the seeded scribe user" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, _} = record(base_args(primary))

      reviewed = incident!(primary.id)
      assert reviewed.reviewed_by_kind == :agent
      assert reviewed.reviewed_by_user_id

      {:ok, user} =
        User
        |> Ash.Query.filter(email == "scribe@agent.local")
        |> Ash.read_one(authorize?: false)

      assert user.id == reviewed.reviewed_by_user_id
      assert to_string(user.email) == "scribe@agent.local"
    end
  end

  describe "reversibility" do
    test "an agent-published write-up can be returned to draft" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, _} = record(base_args(primary, %{publish: true}))
      published = incident!(primary.id)

      assert {:ok, reverted} = Incidents.unpublish(published)
      assert reverted.status == :draft
      assert reverted.published_at == nil
      assert reverted.reviewed_by_kind == :agent
      assert :none = Incidents.anchor(@series)
    end

    test "a dismissed series can be undismissed back to a fresh draft" do
      primary = draft(alert(), @series, @t0)
      scribe = scribe_user()

      assert {:ok, dismissed, _siblings} =
               Incidents.dismiss(primary, "no incident: rule noise", %{
                 id: scribe.id,
                 kind: :human
               })

      assert dismissed.status == :discarded
      assert {:ok, _anchor} = Incidents.anchor(@series)

      assert {:ok, restored} = Incidents.undismiss(dismissed)
      assert restored.status == :draft
      assert restored.discarded_reason == nil
      assert restored.reviewed_at == nil
      assert :none = Incidents.anchor(@series)
    end

    test "undismiss refuses internal dedupe rows" do
      primary = draft(alert(), @series, @t0)

      assert {:ok, internal} =
               Incident.update(
                 primary,
                 %{status: :discarded, discarded_reason: "superseded"},
                 authorize?: false
               )

      assert {:error, {:internal_discard, "superseded"}} = Incidents.undismiss(internal)
    end

    test "unpublish refuses a row that is not published" do
      primary = draft(alert(), @series, @t0)
      assert {:error, {:not_published, "draft"}} = Incidents.unpublish(primary)
    end
  end

  defp error_message(%Ash.Error.Invalid{errors: [error | _]}), do: Exception.message(error)
  defp error_message(%{__struct__: _} = error), do: Exception.message(error)
  defp error_message(other), do: inspect(other)
end

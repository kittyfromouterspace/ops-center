defmodule OpsCenter.Planning.SummaryPageTest do
  @moduledoc """
  B-801: listings returned every ticket's full prose and hid their own
  truncation. Measured on prod 2026-07-29: one default `list_backlog` was
  125 kB showing 6.7% of the queue, with no total and no flag.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Monitoring.Rules.AppDegraded
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.SummaryPage

  @admin %{platform_role: :admin, id: "11111111-1111-1111-1111-111111111111"}

  defp run(action, args \\ %{}) do
    BacklogItem
    |> Ash.ActionInput.for_action(action, args, actor: @admin)
    |> Ash.run_action()
  end

  defp file!(attrs), do: OpsCenter.Factory.create_ticket!(Map.merge(%{title: "t"}, attrs), actor: @admin)

  describe "the envelope" do
    setup do
      for i <- 1..30 do
        file!(%{number: "B-#{100 + i}", impact: rem(i, 5) + 1, complexity: 3})
      end

      :ok
    end

    test "says how much it did not return" do
      {:ok, page} = run(:queue, %{limit: 10})

      assert page["returned"] == 10
      assert page["total"] == 30
      assert page["truncated"] == true
      assert page["next_offset"] == 10
      assert length(page["rows"]) == 10
    end

    test "a complete page is not marked truncated, and offers no next page" do
      {:ok, page} = run(:queue, %{limit: 50})

      assert page["returned"] == 30
      assert page["total"] == 30
      assert page["truncated"] == false
      assert page["next_offset"] == nil
    end

    test "next_offset walks the whole queue without gaps or repeats" do
      numbers =
        0
        |> Stream.unfold(fn
          nil ->
            nil

          offset ->
            {:ok, page} = run(:queue, %{limit: 7, offset: offset})
            {Enum.map(page["rows"], & &1["number"]), page["next_offset"]}
        end)
        |> Enum.to_list()
        |> List.flatten()

      assert length(numbers) == 30
      assert length(Enum.uniq(numbers)) == 30
    end

    test "the page size is capped so 'everything' cannot become the old payload" do
      {:ok, page} = run(:queue, %{limit: 100_000})
      assert page["limit"] == SummaryPage.max_limit()
    end
  end

  describe "compact rows" do
    test "carry triage fields but NOT the prose" do
      file!(%{
        number: "B-500",
        title: "a ticket",
        impact: 4,
        complexity: 2,
        family: "an-epic",
        body: String.duplicate("x", 5_000),
        code_reality: String.duplicate("y", 1_000)
      })

      {:ok, page} = run(:queue)
      assert [row] = page["rows"]

      assert row["number"] == "B-500"
      assert row["title"] == "a ticket"
      assert row["impact"] == 4
      assert row["family"] == "an-epic"
      assert row["comment_count"] == 0

      refute Map.has_key?(row, "body")
      refute Map.has_key?(row, "code_reality")

      # But the caller is told what a get_backlog_item would cost.
      assert row["body_bytes"] == 6_000
    end

    # B-999: `list_soaking` said "Each carries soak_until and soak_rule" and
    # carried neither, so an open-ended soak — which by design NEVER appears in
    # list_graduation_ready — looked identical to a dated one still running.
    # Telling them apart cost one get_backlog_item per ticket, which is exactly
    # the per-record fetch this module exists to avoid.
    test "soaking rows distinguish a dated soak from an open-ended one" do
      # Go through the real :soak action rather than setting the attributes on
      # create — that is the only writer, and it is where ValidateSoakWindow
      # pins soak_until to the rule's own shadow_until/0.
      %{number: "B-600", title: "dated soak"}
      |> file!()
      |> Ash.Changeset.for_update(
        :soak,
        %{
          summary: "deployed, observing",
          soak_until: AppDegraded.shadow_until(),
          soak_rule: "OpsCenter.Monitoring.Rules.AppDegraded"
        },
        actor: @admin
      )
      |> Ash.update!()

      %{number: "B-601", title: "open-ended soak"}
      |> file!()
      |> Ash.Changeset.for_update(:soak, %{summary: "observing, no window"}, actor: @admin)
      |> Ash.update!()

      {:ok, page} = run(:soak_queue)
      rows = Map.new(page["rows"], &{&1["number"], &1})

      # Compare against the rule's own date rather than a literal: ValidateSoakWindow
      # pins the two together on purpose, so hardcoding one here would break the
      # test every time a soak is legitimately extended (as B-1001 just did).
      expected = DateTime.to_iso8601(AppDegraded.shadow_until())

      assert rows["B-600"]["soak_until"] == expected
      assert rows["B-600"]["soak_rule"] == "OpsCenter.Monitoring.Rules.AppDegraded"

      # The open-ended one is the case that matters: present in the listing,
      # explicitly nil, and therefore visibly never going to surface on its own.
      assert Map.has_key?(rows["B-601"], "soak_until")
      assert rows["B-601"]["soak_until"] == nil
      assert rows["B-601"]["soak_rule"] == nil
    end

    test "a listing of prose-heavy tickets stays small" do
      for i <- 1..25 do
        file!(%{number: "B-#{600 + i}", body: String.duplicate("x", 30_000)})
      end

      {:ok, page} = run(:queue, %{limit: 25})

      # 25 tickets holding 750 kB of prose; the listing must not carry it.
      assert page["returned"] == 25
      assert byte_size(Jason.encode!(page)) < 20_000
    end

    test "the full prose is still one call away" do
      file!(%{number: "B-700", body: "the whole story"})

      {:ok, item} = BacklogItem.by_number("B-700", actor: @admin)
      assert item.body == "the whole story"
    end
  end

  describe "each listing keeps its own filter and sort" do
    setup do
      file!(%{number: "B-800", impact: 5, complexity: 1})
      file!(%{number: "B-801", impact: 1, complexity: 5})
      shipped = file!(%{number: "B-802", impact: 3})
      {:ok, _} = BacklogItem.ship(shipped, %{summary: "done"}, actor: @admin)
      :ok
    end

    test "the queue excludes shipped and stays leverage-sorted" do
      {:ok, page} = run(:queue)

      assert Enum.map(page["rows"], & &1["number"]) == ["B-800", "B-801"]
      assert page["total"] == 2
    end

    test "the archive is only shipped" do
      {:ok, page} = run(:archive)

      assert Enum.map(page["rows"], & &1["number"]) == ["B-802"]
    end

    test "search facets still apply, and total reflects the match count" do
      {:ok, page} = run(:find, %{query: "B-801"})

      assert Enum.map(page["rows"], & &1["number"]) == ["B-801"]
      assert page["total"] == 1
      assert page["truncated"] == false
    end
  end

  describe "authorization still applies" do
    test "an unauthenticated caller gets nothing" do
      file!(%{number: "B-900"})

      assert {:error, _} =
               BacklogItem
               |> Ash.ActionInput.for_action(:queue, %{}, actor: nil)
               |> Ash.run_action()
    end
  end
end

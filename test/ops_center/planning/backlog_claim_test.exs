defmodule OpsCenter.Planning.BacklogClaimTest do
  use OpsCenter.DataCase, async: true

  import Ecto.Query

  alias Ash.Resource.Info
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query

  @admin %{
    platform_role: :admin,
    id: "11111111-1111-1111-1111-111111111111",
    email: "admin@example.org"
  }
  # B-5423: the ops agent's key is a mission user flagged agent_principal; that
  # flag is what lets it reach tickets with no mission.
  @agent_key %{
    platform_role: :mission_user,
    agent_principal: true,
    id: "22222222-2222-2222-2222-222222222222",
    email: "ops-agent@example.org"
  }

  defp open_item(number) do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(%{number: number, title: "t", impact: 3, complexity: 2},
        actor: @admin
      )

    item
  end

  defp run(action, args, actor \\ @agent_key) do
    BacklogClaim
    |> Ash.ActionInput.for_action(action, args, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp claim(number, agent, host, extra \\ %{}, actor \\ @agent_key) do
    run(:claim, Map.merge(%{number: number, agent: agent, host: host}, extra), actor)
  end

  defp reload(item) do
    {:ok, item} =
      BacklogItem.by_number(item.number,
        actor: @admin,
        load: [:live_claim_count, :claimants, :implemented_local_claimants]
      )

    item
  end

  defp claims_for(item) do
    BacklogClaim
    |> Ash.Query.filter(backlog_item_id == ^item.id)
    |> Ash.read!(authorize?: false)
  end

  defp verbs(item) do
    {:ok, rows} = BacklogActivity.for_item(item.id, authorize?: false)
    Enum.map(rows, & &1.action)
  end

  describe "claim/attribution" do
    test "attributes the claim to {actor, agent, host} and makes it live on the ticket" do
      item = open_item("B-900")

      assert {:ok, result} =
               claim("B-900", "claude_code", "dev-laptop", %{
                 branch: "b900-claims",
                 note: "taking the resource"
               })

      assert result["status"] == "ok"
      assert result["claimant"] == "claude_code@dev-laptop"
      assert result["forked"] == false
      assert result["other_claimants"] == []

      assert [claim] = claims_for(item)
      assert claim.agent == "claude_code"
      assert claim.host == "dev-laptop"
      assert claim.branch == "b900-claims"
      assert claim.state == :active
      # The MCP identity behind the key, denormalized so it survives rotation.
      assert claim.actor_id == @agent_key.id
      assert claim.actor_label == "ops-agent@example.org"

      assert reload(item).claimants == ["claude_code@dev-laptop"]
      assert :claimed in verbs(item)
    end

    test "a non-admin key may claim even though it may not edit the ticket" do
      item = open_item("B-901")

      assert {:ok, _} = claim("B-901", "ops_agent", "server4")
      assert {:error, _} = BacklogItem.update(item, %{title: "hijacked"}, actor: @agent_key)
    end

    test "re-claiming from the same agent+host renews in place (idempotent)" do
      item = open_item("B-902")

      assert {:ok, first} = claim("B-902", "claude_code", "dev-laptop", %{lease_hours: 1})
      assert [%{claimed_at: originally_claimed_at}] = claims_for(item)

      assert {:ok, second} = claim("B-902", "claude_code", "dev-laptop", %{lease_hours: 24})

      assert [claim] = claims_for(item)
      # First-claim time survives the renew; liveness rides on renewed_at.
      assert claim.claimed_at == originally_claimed_at
      assert DateTime.compare(claim.renewed_at, claim.claimed_at) in [:gt, :eq]
      assert second["expires_at"] > first["expires_at"]
      assert reload(item).live_claim_count == 1
    end

    test "refuses an unknown number and an already-shipped ticket" do
      item = open_item("B-903")
      {:ok, _} = BacklogItem.ship(item, %{summary: "done"}, actor: @admin)

      assert {:error, error} = claim("B-903", "claude_code", "dev-laptop")
      assert Exception.message(error) =~ "already shipped"

      assert {:error, error} = claim("B-999999", "claude_code", "dev-laptop")
      assert Exception.message(error) =~ "no backlog item"
    end
  end

  describe "MCP payload shape" do
    # Ash 3 defaults aggregates to private, and a private aggregate is loaded
    # but never serialized — which silently emptied the claim fields over MCP
    # the first time this deployed. Pin it.
    test "the claim aggregates are public so they reach MCP clients" do
      for name <- [:live_claim_count, :claimants, :implemented_local_claimants] do
        assert %{public?: true} = Info.aggregate(BacklogItem, name),
               "BacklogItem.#{name} must be public? true or MCP callers never see it"
      end

      for name <- [:item_number, :item_title, :item_status] do
        assert %{public?: true} = Info.aggregate(BacklogClaim, name),
               "BacklogClaim.#{name} must be public? true or a claim listing cannot name its ticket"
      end
    end

    # `public?` alone is NOT enough: AshAi's serializer emits public
    # *attributes* and only includes an aggregate when the TOOL loads it. The
    # first fix shipped public? and the payload was still empty — pin the tool
    # load, which is the thing that actually reaches the caller.
    test "get_backlog_item loads the claim fields into its response" do
      loads = Map.new(AshAi.Info.tools(OpsCenter.Planning), &{&1.name, &1.load || []})

      for field <- [:claimants, :live_claim_count, :implemented_local_claimants] do
        assert field in loads[:get_backlog_item],
               "get_backlog_item must load #{field} or MCP callers never see who is on a ticket"
      end

      assert :item_number in loads[:list_backlog_claims],
             "list_backlog_claims must load item_number or a claim cannot name its ticket"
    end

    # B-801 moved the listing tools off resource reads onto compact generic
    # actions, because AshAi's serializer cannot drop a ticket's prose from a
    # listing. The `load:` assertion above therefore no longer applies to them —
    # but the PROPERTY it protected does, so it is asserted where the fields now
    # actually reach the caller: the row projection.
    test "the compact listing rows still name who is on a ticket" do
      row =
        OpsCenter.Planning.SummaryPage.summarise(%BacklogItem{
          number: "B-1",
          title: "t",
          status: :open,
          claimants: ["claude_code@dev-laptop"],
          live_claim_count: 1,
          implemented_local_claimants: [],
          comment_count: 0
        })

      assert row["claimants"] == ["claude_code@dev-laptop"]
      assert row["live_claim_count"] == 1
      assert Map.has_key?(row, "implemented_local_claimants")
    end

    test "a live claim carries the ticket it is on" do
      open_item("B-940")
      assert {:ok, _} = claim("B-940", "claude_code", "dev-laptop")

      assert {:ok, [live]} = BacklogClaim.live(%{number: "B-940"}, actor: @agent_key)
      assert live.item_number == "B-940"
      assert live.item_status == :open
    end
  end

  describe "fork detection" do
    test "a second claimant succeeds, is reported as forked, and both are visible" do
      item = open_item("B-910")

      assert {:ok, _} = claim("B-910", "claude_code", "dev-laptop")
      assert {:ok, second} = claim("B-910", "codex", "server4", %{}, @admin)

      # Claims are advisory: the second claim STANDS, it just says so loudly.
      assert second["forked"] == true
      assert [%{"claimant" => "claude_code@dev-laptop"}] = second["other_claimants"]
      assert second["advice"] =~ "FORKED"

      item = reload(item)
      assert item.live_claim_count == 2
      assert Enum.sort(item.claimants) == ["claude_code@dev-laptop", "codex@server4"]

      {:ok, forked} = BacklogItem.forked(actor: @admin)
      assert "B-910" in Enum.map(forked, & &1.number)
    end

    test "the same agent on two hosts is two checkouts, so it forks" do
      item = open_item("B-911")

      assert {:ok, _} = claim("B-911", "claude_code", "dev-laptop")
      assert {:ok, second} = claim("B-911", "claude_code", "server4")

      assert second["forked"] == true
      assert reload(item).live_claim_count == 2
    end

    test "an expired lease is not a claim — the ticket looks free again, no reaper" do
      item = open_item("B-912")
      assert {:ok, _} = claim("B-912", "claude_code", "dev-laptop")

      expire_claims(item)

      item = reload(item)
      assert item.live_claim_count == 0
      assert item.claimants == []

      {:ok, forked} = BacklogItem.forked(actor: @admin)
      refute "B-912" in Enum.map(forked, & &1.number)

      # …and a fresh claimant is therefore not told it is forking.
      assert {:ok, result} = claim("B-912", "codex", "server4")
      assert result["forked"] == false
    end

    test "list_backlog_claims (the :live read) shows only live claims" do
      item = open_item("B-913")
      assert {:ok, _} = claim("B-913", "claude_code", "dev-laptop")
      assert {:ok, _} = claim("B-913", "codex", "server4")

      {:ok, live} = BacklogClaim.live(%{number: "B-913"}, actor: @agent_key)

      assert Enum.sort(Enum.map(live, & &1.claimant)) == [
               "claude_code@dev-laptop",
               "codex@server4"
             ]

      expire_claims(item)
      assert {:ok, []} = BacklogClaim.live(%{number: "B-913"}, actor: @agent_key)
    end
  end

  describe "implemented_local attribution" do
    test "records whose checkout holds the undeployed code and flips the ticket status" do
      item = open_item("B-920")
      assert {:ok, _} = claim("B-920", "claude_code", "dev-laptop", %{branch: "b920"})

      assert {:ok, result} =
               run(:mark_implemented, %{
                 number: "B-920",
                 agent: "claude_code",
                 host: "dev-laptop",
                 commit: "abc1234",
                 summary: "resource + tools done, deploy owed"
               })

      assert result["backlog_status"] == "implemented_local"
      assert result["claimant"] == "claude_code@dev-laptop"
      assert result["commit"] == "abc1234"

      item = reload(item)
      assert item.status == :implemented_local
      # The question the bare status could never answer.
      assert item.implemented_local_claimants == ["claude_code@dev-laptop"]

      assert [claim] = claims_for(item)
      assert claim.state == :implemented_local
      assert claim.commit_sha == "abc1234"
      assert claim.branch == "b920"
      assert :implemented_local in verbs(item)
    end

    test "opens a claim implicitly when the reporter had none" do
      item = open_item("B-921")

      assert {:ok, result} =
               run(:mark_implemented, %{number: "B-921", agent: "codex", host: "server4"})

      assert result["claimant"] == "codex@server4"
      assert reload(item).implemented_local_claimants == ["codex@server4"]
    end

    test "renewing a claim does not demote it back to :active" do
      item = open_item("B-922")
      assert {:ok, _} = claim("B-922", "claude_code", "dev-laptop")

      assert {:ok, _} =
               run(:mark_implemented, %{
                 number: "B-922",
                 agent: "claude_code",
                 host: "dev-laptop"
               })

      assert {:ok, renewed} = claim("B-922", "claude_code", "dev-laptop")
      assert renewed["state"] == "implemented_local"
      assert reload(item).implemented_local_claimants == ["claude_code@dev-laptop"]
    end
  end

  describe "release" do
    test "takes the claimant out of the working set without touching ticket status" do
      item = open_item("B-930")
      assert {:ok, _} = claim("B-930", "claude_code", "dev-laptop")
      assert {:ok, _} = claim("B-930", "codex", "server4")

      assert {:ok, result} =
               run(:release, %{
                 number: "B-930",
                 agent: "claude_code",
                 host: "dev-laptop",
                 summary: "handed to codex"
               })

      assert result["remaining_claimants"] == ["codex@server4"]

      item = reload(item)
      assert item.status == :open
      assert item.claimants == ["codex@server4"]
      assert :released in verbs(item)
    end

    test "refuses to release a claim that does not exist" do
      open_item("B-931")

      assert {:error, error} =
               run(:release, %{number: "B-931", agent: "claude_code", host: "dev-laptop"})

      assert Exception.message(error) =~ "no claim on B-931"
    end
  end

  # Age the lease out the way wall-clock would (no action writes expires_at
  # backwards, so this goes straight to the table).
  defp expire_claims(item) do
    past = DateTime.shift(DateTime.utc_now(), hour: -1)

    OpsCenter.Repo.update_all(
      from(c in "backlog_claims", where: c.backlog_item_id == type(^item.id, :binary_id)),
      set: [expires_at: past]
    )
  end
end

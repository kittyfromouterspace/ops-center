defmodule OpsCenter.Planning.NumberAllocatorTest do
  @moduledoc """
  B-802: filing a ticket must not require the caller to guess the next B-NNN.

  The guess was not a small ask — the documented procedure could not see the
  real maximum (see `OpsCenter.Planning.NumberAllocator`), so these lock the
  behaviour that removes the need to guess at all.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Resource.Info
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.NumberAllocator

  @admin %{platform_role: :admin, id: "11111111-1111-1111-1111-111111111111"}

  # B-849: allocation comes from a sequence, which the sandbox cannot roll back.
  # `DataCase.setup_sandbox/1` resets it per sync test, so every test below reads
  # as if the queue were empty.

  defp file!(attrs), do: OpsCenter.Factory.create_ticket!(Map.merge(%{title: "t"}, attrs), actor: @admin)

  # The repo's connection settings with the sandbox pool stripped, for the one
  # test that genuinely needs a second session.
  defp sandbox_free_config do
    Keyword.drop(OpsCenter.Repo.config(), [
      :pool,
      :pool_size,
      :ownership_timeout,
      :migration_lock,
      :priv,
      :show_sensitive_data_on_connection_error
    ])
  end

  describe "create without a number" do
    test "allocates the next one and returns it" do
      file!(%{number: "B-900"})

      item = file!(%{title: "no number supplied"})

      assert item.number == "B-901"
      assert item.title == "no number supplied"
    end

    test "an explicitly supplied number is left alone" do
      item = file!(%{number: "B-950"})
      assert item.number == "B-950"
    end

    test "allocates from the global maximum, not from the caller's slice of the queue" do
      # The bug this closes: `list_backlog` is leverage-sorted and capped, so a
      # caller deriving the max from what it can SEE lands far below the truth.
      file!(%{number: "B-700", impact: 5, complexity: 1})
      file!(%{number: "B-899", impact: 1, complexity: 5, status: :deferred})

      assert file!(%{}).number == "B-900"
    end

    test "never fills a historical gap — numbers only move forward" do
      file!(%{number: "B-500"})
      file!(%{number: "B-800"})

      # B-501..B-799 are free; reusing one would make two pieces of work share
      # an identifier in everyone's notes and commit messages.
      assert file!(%{}).number == "B-801"
    end

    test "the first ticket in an empty queue is B-1" do
      assert file!(%{}).number == "B-1"
    end

    test "a non-conforming number does not derail allocation" do
      file!(%{number: "B-100"})
      # B-5396: :create now refuses a number that is not B-<digits>; the
      # import path can still bring one in.
      BacklogItem.upsert!("OC-C", %{title: "t"}, actor: @admin)

      assert file!(%{}).number == "B-101"
    end
  end

  describe "next_number/0" do
    test "continues from the highest number filed so far" do
      file!(%{number: "B-42"})
      assert NumberAllocator.next_number() == "B-43"
    end

    test "an abandoned transaction holding the old lock cannot block it (B-849)" do
      # The regression, reproduced against real Postgres: allocation used to take
      # `pg_advisory_xact_lock` and hold it to commit, so one create that stalled
      # mid-transaction queued every other one behind it for 28 minutes.
      #
      # A separate REAL connection is needed — the test sandbox shares one
      # connection, so it cannot express two sessions contending at all. This one
      # only takes an advisory lock and rolls back, so it writes nothing.
      {:ok, blocker} = Postgrex.start_link(sandbox_free_config())

      Postgrex.query!(blocker, "BEGIN", [])
      # 802_799 was the retired advisory-lock key.
      Postgrex.query!(blocker, "SELECT pg_advisory_xact_lock(802799)", [])

      try do
        # Would have blocked until the abandoned transaction ended.
        assert "B-" <> _ = NumberAllocator.next_number()
      after
        Postgrex.query!(blocker, "ROLLBACK", [])
        GenServer.stop(blocker)
      end
    end

    test "never reissues a number, even after the highest ticket is deleted (B-849)" do
      # `max() + 1` DID reissue: deleting the top ticket lowered the maximum, so
      # the next allocation handed out a number already recorded in commit
      # messages and other tickets. That happened in prod on 2026-07-30.
      top = file!(%{number: "B-300"})
      assert file!(%{}).number == "B-301"

      Ash.destroy!(top, actor: @admin)

      refute file!(%{}).number in ["B-300", "B-301"]
    end

    test "skips a number that was filed outside the sequence" do
      # An import or a hand-written INSERT can land above the sequence without
      # moving it. The draw must walk past it rather than collide.
      file!(%{number: "B-10"})
      OpsCenter.Repo.query!("SELECT setval('backlog_item_number_seq', 9, true)")

      assert NumberAllocator.next_number() == "B-11"
    end
  end

  describe "the number is still required at the resource level" do
    test "the attribute stays non-nullable — only the INPUT is optional" do
      attr = Info.attribute(BacklogItem, :number)
      refute attr.allow_nil?

      action = Info.action(BacklogItem, :create)
      assert :number in action.allow_nil_input
    end
  end

  describe "the automated filing paths still work" do
    test "file_agent_finding allocates through the shared allocator" do
      file!(%{number: "B-880"})

      {:ok, result} =
        OpsCenter.Domain.AgentFindingFile
        |> Ash.ActionInput.for_action(
          :file,
          %{
            trigger_type: "alert",
            trigger_id: "alert-1",
            title: "something is wrong",
            summary: "the diagnosis",
            recommended_action: "do the thing"
          },
          actor: @admin
        )
        |> Ash.run_action()

      assert result["number"] == "B-881"
    end
  end
end

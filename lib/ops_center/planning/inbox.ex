defmodule OpsCenter.Planning.Inbox do
  @moduledoc """
  What is waiting for a person (B-5424, owner direction 2026-12-27).

  Two kinds of thing, kept apart in the data model and brought together only
  here:

    * **questions** asked of them on a comment (B-78,
      `BacklogActivity :waiting_for_me`). A question leaves the list when the
      person replies on the ticket page.
    * **assigned** tickets, open and not declined (B-5422,
      `BacklogItem :inbox`). An accepted ticket stays listed until it closes.

  The MCP tool `my_inbox`, the Inbox page, the "Waiting for you" section on
  the Backlog page, the sidebar badge and Mission Control all read this
  module, so their lists and counts cannot disagree.

  A question on a ticket that is also assigned to the same person is listed
  once, under assigned, with `question_waiting: true`, and counted once.

  Everything is read as the actor: the read scope of B-5423 applies.
  """

  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  @max_rows 200

  @type ticket :: %{required(:question_waiting) => boolean(), optional(atom()) => term()}
  @type waiting :: %{questions: [BacklogActivity.t()], assigned: [ticket()]}

  @doc """
  The two lists for `actor`. Options narrow the assigned list only: `:agent`
  (an agent name: that agent's tickets plus those with no agent), `:state`
  (`:pending` or `:accepted`) and `:project` (a mission slug).

  An assigned ticket is a map of the ticket's fields plus `:question_waiting`.
  """
  @spec waiting(term(), keyword()) :: waiting()
  def waiting(actor, opts \\ [])

  def waiting(%{id: id} = actor, opts) when is_binary(id) do
    questions = questions(actor)
    asked = MapSet.new(questions, & &1.backlog_item_id)
    assigned = assigned(actor, opts)
    assigned_ids = MapSet.new(assigned, & &1.id)

    %{
      questions: Enum.reject(questions, &MapSet.member?(assigned_ids, &1.backlog_item_id)),
      assigned:
        Enum.map(assigned, fn item ->
          item |> Map.from_struct() |> Map.put(:question_waiting, MapSet.member?(asked, item.id))
        end)
    }
  end

  def waiting(_actor, _opts), do: %{questions: [], assigned: []}

  @doc """
  The numbers behind a badge: open questions, pending assignments (accepted
  ones are listed but no longer ask for anything), and their sum.
  """
  @spec counts(term()) :: %{
          questions: non_neg_integer(),
          pending: non_neg_integer(),
          total: non_neg_integer()
        }
  def counts(actor), do: counts_of(waiting(actor))

  @doc "The same numbers from lists already loaded."
  @spec counts_of(waiting()) :: %{
          questions: non_neg_integer(),
          pending: non_neg_integer(),
          total: non_neg_integer()
        }
  def counts_of(%{questions: questions, assigned: assigned}) do
    pending = Enum.count(assigned, &(&1.assignment_state == :pending))
    %{questions: length(questions), pending: pending, total: length(questions) + pending}
  end

  @doc "Open tickets `actor` asked for, newest first, with assignee and state."
  @spec sent(term()) :: [BacklogItem.t()]
  def sent(%{id: id} = actor) when is_binary(id) do
    BacklogItem
    |> Ash.Query.for_read(:sent, %{}, actor: actor)
    |> Ash.Query.limit(@max_rows)
    |> read(actor)
  end

  def sent(_actor), do: []

  defp questions(actor) do
    BacklogActivity
    |> Ash.Query.for_read(:waiting_for_me, %{}, actor: actor)
    |> Ash.Query.limit(@max_rows)
    |> read(actor)
  end

  defp assigned(actor, opts) do
    args =
      opts
      |> Keyword.take([:agent, :state, :project])
      |> Map.new()
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    BacklogItem
    |> Ash.Query.for_read(:inbox, args, actor: actor)
    |> Ash.Query.limit(@max_rows)
    |> read(actor)
  end

  # A read that fails (a bad option, the database away) is an empty list here:
  # the inbox sits on every page and must not take the page down.
  defp read(query, actor) do
    case Ash.read(query, actor: actor) do
      {:ok, rows} -> rows
      {:error, _} -> []
    end
  end
end

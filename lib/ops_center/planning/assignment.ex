defmodule OpsCenter.Planning.Assignment do
  @moduledoc """
  Who a backlog ticket can be assigned to (B-5422).

  An assignee is an active user who may read the ticket. People and agents are
  both `User` rows; an agent that runs on its owner's key is named with
  `assignee_agent` on the ticket, not here.

  Every refusal is the same message. "No such address", "not active" and "may
  not read this ticket" must not be told apart, or assigning becomes a way to
  test which e-mail addresses have an account.
  """

  alias OpsCenter.Accounts.User
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query

  @refused "This person can't be assigned this ticket. Choose an active user who can read it."

  @doc "The one refusal message."
  @spec refused_message() :: String.t()
  def refused_message, do: @refused

  @doc "Active users, the pool every assignee comes from (same shape as `AskablePerson.query/1`)."
  @spec query() :: Ash.Query.t()
  def query do
    User
    |> Ash.Query.filter(status == :active)
    |> Ash.Query.sort(email: :asc)
  end

  @doc """
  Resolve `to` (an e-mail address, or `"me"` for the actor) to the id of a user
  who may be assigned `item`.
  """
  @spec resolve(String.t() | nil, term(), BacklogItem.t()) :: {:ok, String.t()} | :error
  def resolve("me", %{id: id}, _item) when is_binary(id), do: {:ok, id}

  def resolve(to, _actor, item) when is_binary(to) do
    address = String.trim(to)

    # authz: answers only yes or no, and both noes read the same to the caller.
    with false <- address in ["", "me"],
         {:ok, %User{} = user} <-
           query() |> Ash.Query.filter(email == ^address) |> Ash.read_one(authorize?: false),
         true <- can_read?(user, item) do
      {:ok, user.id}
    else
      _ -> :error
    end
  end

  def resolve(_to, _actor, _item), do: :error

  @doc "The same check for a known user id (the mission's ticket owner)."
  @spec resolve_id(String.t() | nil, BacklogItem.t()) :: {:ok, String.t()} | :error
  def resolve_id(user_id, item) when is_binary(user_id) do
    # authz: as in resolve/3.
    with {:ok, %User{} = user} <-
           query() |> Ash.Query.filter(id == ^user_id) |> Ash.read_one(authorize?: false),
         true <- can_read?(user, item) do
      {:ok, user.id}
    else
      _ -> :error
    end
  end

  def resolve_id(_user_id, _item), do: :error

  @doc "May `user` read `item`? The BacklogItem read policy decides (B-5423)."
  @spec can_read?(term(), BacklogItem.t()) :: boolean()
  def can_read?(user, %{id: item_id}) do
    BacklogItem
    |> Ash.Query.filter(id == ^item_id)
    |> Ash.exists?(actor: user)
  end
end

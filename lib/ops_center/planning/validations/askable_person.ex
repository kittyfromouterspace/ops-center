defmodule OpsCenter.Planning.Validations.AskablePerson do
  @moduledoc """
  B-78: a ticket question can only go to someone able to answer it. Replies are
  comments, which only admins may write, so that is an active admin who is a
  person (not an agent identity) and not the one asking.
  """

  use Ash.Resource.Validation

  alias OpsCenter.Accounts.User

  require Ash.Query

  @doc "The users `actor` may ask, by email."
  @spec query(map() | nil) :: Ash.Query.t()
  def query(%{id: id}), do: Ash.Query.filter(query(nil), id != ^id)

  def query(_actor) do
    User
    |> Ash.Query.filter(platform_role == :admin and status == :active and agent_principal == false)
    |> Ash.Query.sort(email: :asc)
  end

  @impl true
  def validate(changeset, _opts, context) do
    case Ash.Changeset.get_argument(changeset, :ask_user_id) do
      nil ->
        :ok

      user_id ->
        # authz: only answers yes or no about an id the caller already has.
        if context.actor
           |> query()
           |> Ash.Query.filter(id == ^user_id)
           |> Ash.exists?(authorize?: false),
           do: :ok,
           else: {:error, message: "This person can't be asked. Choose another active admin."}
    end
  end
end

defmodule OpsCenter.Accounts.User.Validations.NotSelf do
  @moduledoc "B-5399: the acting user cannot run this action on their own account."
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, context) do
    case context.actor do
      %{id: id} when id == changeset.data.id ->
        {:error, field: :status, message: "you cannot deactivate your own account"}

      _ ->
        :ok
    end
  end
end

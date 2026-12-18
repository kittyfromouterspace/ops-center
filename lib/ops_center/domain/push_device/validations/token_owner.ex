defmodule OpsCenter.Domain.PushDevice.Validations.TokenOwner do
  @moduledoc false
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    token = Ash.Changeset.get_attribute(changeset, :expo_push_token)
    user_id = Ash.Changeset.get_attribute(changeset, :user_id)

    cond do
      is_nil(token) or is_nil(user_id) ->
        :ok

      existing(token) in [nil, user_id] ->
        :ok

      true ->
        {:error,
         Ash.Error.Changes.InvalidAttribute.exception(
           field: :expo_push_token,
           message: "already registered by another account — remove that install's registration first"
         )}
    end
  end

  defp existing(token) do
    OpsCenter.Domain.PushDevice
    |> Ash.Query.filter(expo_push_token == ^token)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, row} -> row && row.user_id
      {:error, _} -> nil
    end
  end
end

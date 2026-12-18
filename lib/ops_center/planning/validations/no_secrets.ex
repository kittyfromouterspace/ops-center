defmodule OpsCenter.Planning.Validations.NoSecrets do
  @moduledoc """
  Rejects backlog writes whose title or body looks like it contains a secret
  (B-291). Reuses the shared `OpsCenter.Agent.Memory` patterns so the planning
  write surface and the agent memory surface stay consistent. A backlog ticket
  is the wrong place for a private key or token — the export (B-293) and the
  Recollect ingest (B-294) would both leak it.
  """

  use Ash.Resource.Validation

  alias OpsCenter.Agent.Memory

  @fields [:title, :body]

  @impl true
  def validate(changeset, _opts, _context) do
    leaked =
      Enum.find(@fields, fn field ->
        changeset
        |> Ash.Changeset.get_attribute(field)
        |> Memory.possible_secret?()
      end)

    case leaked do
      nil ->
        :ok

      field ->
        {:error, field: field, message: "looks like it contains a secret (private key/token/password) — remove it"}
    end
  end
end

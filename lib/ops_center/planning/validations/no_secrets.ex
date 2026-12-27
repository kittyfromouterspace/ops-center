defmodule OpsCenter.Planning.Validations.NoSecrets do
  @moduledoc """
  Rejects backlog writes whose title or body looks like it contains a secret
  (B-291). Reuses the shared `OpsCenter.Agent.Memory` patterns so the planning
  write surface and the agent memory surface stay consistent. A backlog ticket
  is the wrong place for a private key or token — the export (B-293) and the
  Recollect ingest (B-294) would both leak it.

  With `arguments: [...]` it checks those action arguments instead (B-78: a
  comment is an argument, and it is copied to the ticketing provider too).
  """

  use Ash.Resource.Validation

  alias OpsCenter.Agent.Memory

  @fields [:title, :body]

  @impl true
  def validate(changeset, opts, _context) do
    {fields, get} =
      case opts[:arguments] do
        nil -> {@fields, &Ash.Changeset.get_attribute/2}
        arguments -> {arguments, &Ash.Changeset.get_argument/2}
      end

    leaked = Enum.find(fields, &(changeset |> get.(&1) |> Memory.possible_secret?()))

    case leaked do
      nil ->
        :ok

      field ->
        {:error, field: field, message: "looks like it contains a secret (private key/token/password) — remove it"}
    end
  end
end

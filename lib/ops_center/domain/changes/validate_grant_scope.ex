defmodule OpsCenter.Domain.Changes.ValidateGrantScope do
  @moduledoc """
  Ash validation for `CapabilityGrant` creates (B-1452): a grant must
  carry the scope fields its `grant_type` verifies against, otherwise
  the subject binding is vacuous — a `:runtime_heartbeat` grant with no
  project/server scope would authenticate "some VM, anywhere", which is
  the shared-bearer problem all over again.
  """

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    grant_type = Ash.Changeset.get_attribute(changeset, :grant_type)

    required =
      case grant_type do
        :runtime_heartbeat -> [:slug, :server_name]
        :host_observation -> [:server_name]
        :project_domains -> [:slug]
        :gate_runner -> [:slug]
        :ssh_cert_minter -> [:slug]
        :github_token_minter -> [:slug]
        :build_worker -> []
        _ -> []
      end

    missing =
      for field <- required,
          is_nil(Ash.Changeset.get_attribute(changeset, field)),
          do: field

    case missing do
      [] ->
        :ok

      missing ->
        {:error,
         Enum.map(missing, fn field ->
           Ash.Error.Changes.InvalidAttribute.exception(
             field: field,
             message: "is required for a #{grant_type} grant",
             value: nil,
             required?: true
           )
         end)}
    end
  end
end

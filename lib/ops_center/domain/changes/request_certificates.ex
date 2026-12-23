defmodule OpsCenter.Domain.Changes.RequestCertificates do
  @moduledoc """
  B-36: request a Let's Encrypt certificate for every name a provisioned
  project newly serves.

  Saving `domain` or `domains`, or a project becoming provisioned, only updated
  routing; nothing asked for a certificate, so HAProxy served its default one
  for the new name. After a successful update this enqueues `IssueCertificate`
  for each name that is new to a provisioned project (every name when it has
  just become provisioned). The job waits for DNS and has a unique window, so
  enqueueing before DNS is ready, or twice, is safe.
  """
  use Ash.Resource.Change

  alias OpsCenter.Jobs.IssueCertificate

  @impl true
  def change(changeset, _opts, _context) do
    before = changeset.data

    Ash.Changeset.after_action(changeset, fn _cs, project ->
      for name <- new_names(before, project), do: IssueCertificate.request(name, project.slug)
      {:ok, project}
    end)
  end

  @doc false
  def new_names(before, after_) do
    if after_.provisioned do
      old = if before.provisioned, do: names(before), else: []
      names(after_) -- old
    else
      []
    end
  end

  defp names(p), do: (List.wrap(p.domain) ++ List.wrap(p.domains)) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()
end

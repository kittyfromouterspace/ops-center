defmodule OpsCenterWeb.Api.V1.ReleaseController do
  @moduledoc """
  `GET /api/v1/release`: the release the channel last finished rolling out
  (`ReleaseCandidate` in `:done`, latest `finished_at`). Ansible's
  `release_ref` role reads it, so an inventory no longer pins a release that
  the channel has already moved past.

  Fleet operators only (the read policy of `ReleaseCandidate`). 404 with
  `{"release": null}` when the channel never finished a rollout, e.g. on a
  platform installed by Ansible alone.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.ReleaseCandidate

  require Ash.Query

  def show(conn, _params) do
    user = conn.assigns.current_user

    if OpsCenter.Access.fleet_operator?(user) do
      ReleaseCandidate
      |> Ash.Query.filter(state == :done and not is_nil(finished_at))
      |> Ash.Query.sort(finished_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read(actor: user)
      |> case do
        {:ok, [c]} -> json(conn, %{release: c.version, finished_at: c.finished_at})
        {:ok, []} -> conn |> put_status(404) |> json(%{release: nil})
        {:error, _} -> conn |> put_status(403) |> json(%{error: "fleet operators only"})
      end
    else
      conn |> put_status(403) |> json(%{error: "fleet operators only"})
    end
  end
end

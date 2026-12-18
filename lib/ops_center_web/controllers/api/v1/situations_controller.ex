defmodule OpsCenterWeb.Api.V1.SituationsController do
  @moduledoc """
  B-2620: the owner labels a situation from the phone — the same one-click
  LIVE verdict as Mission Control (`Dispositions.record_owner/5`): it cites the
  situation's own member signals, and live semantics apply (true_positive →
  investigating, anything else → dismissed). Admin-only, enforced here and
  again in `Dispositions.check_mode/2`.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Insight.Dispositions

  require Logger

  def label(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user

    if user.platform_role == :admin do
      case Dispositions.record_owner(id, params["verdict"], params["note"], user) do
        {:ok, r} ->
          json(conn, %{
            "situation_id" => r.situation_id,
            "verdict" => to_string(r.verdict),
            "status" => to_string(r.status),
            "disposition" => r.disposition
          })

        {:error, e} ->
          Logger.info("situation label by #{user.email} on #{id} refused: #{inspect(e)}")
          message = message(e)
          status = if message =~ "no situation", do: :not_found, else: :unprocessable_entity
          conn |> put_status(status) |> json(%{"error" => message})
      end
    else
      conn |> put_status(:forbidden) |> json(%{"error" => "labelling situations is admin-only"})
    end
  end

  defp message(%{errors: [first | _]}), do: Exception.message(first)
  defp message(e) when is_exception(e), do: Exception.message(e)
  defp message(e), do: inspect(e)
end

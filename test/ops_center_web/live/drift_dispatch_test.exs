defmodule OpsCenterWeb.DriftDispatchTest do
  @moduledoc """
  B-5396: opening the dispatch dialog on /drift crashed the page (a PID in an
  attribute), and the reason never reached the server. The dialog is a form:
  the reason is submitted with it, required, and written to the audit row.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Factory

  require Ash.Query

  setup %{conn: conn} do
    project = Factory.create!(:project)
    server = Factory.create!(:server)
    {:ok, view, _} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/drift")
    %{view: view, project: project, server: server}
  end

  defp open(view, project, server, action \\ "abandon_swap") do
    render_click(view, "open_dispatch", %{
      "action" => action,
      "slug" => project.slug,
      "server" => server.name,
      "target" => ""
    })
  end

  defp audit(project) do
    OperatorAction |> Ash.Query.filter(project_id == ^project.id) |> Ash.read!(authorize?: false)
  end

  test "the dialog opens as a form with a required reason", %{view: view, project: p, server: s} do
    open(view, p, s)

    assert has_element?(view, "#dispatch-form")
    assert has_element?(view, ~s(#dispatch-form input[name="reason"][required]))
    assert has_element?(view, ~s(#dispatch-form button[type="submit"]))
    refute has_element?(view, "#dispatch-form [phx-value-reason]")
  end

  test "an empty reason is refused with a message and nothing is dispatched", %{
    view: view,
    project: p,
    server: s
  } do
    open(view, p, s)
    view |> form("#dispatch-form", %{"reason" => "   "}) |> render_submit()

    assert has_element?(view, "#dispatch-reason-error")
    assert has_element?(view, "#dispatch-form")
    assert audit(p) == []
  end

  test "the typed reason reaches the audit row and the dialog closes", %{
    view: view,
    project: p,
    server: s
  } do
    open(view, p, s)

    view
    |> form("#dispatch-form", %{"reason" => "stuck swap, manual recovery"})
    |> render_submit()

    assert [
             %{
               action_type: :abandon_swap,
               reason: "stuck swap, manual recovery",
               actor_email: email
             }
           ] = audit(p)

    assert is_binary(email)
    refute has_element?(view, "#dispatch-form")
  end

  test "cancel closes the dialog", %{view: view, project: p, server: s} do
    open(view, p, s)
    view |> element("#dispatch-cancel") |> render_click()

    refute has_element?(view, "#dispatch-form")
  end

  test "an action the page does not offer is ignored", %{view: view, project: p, server: s} do
    open(view, p, s, "delete_everything")

    refute has_element?(view, "#dispatch-form")
  end
end

defmodule OpsCenterWeb.ResetRequestLiveTest do
  @moduledoc """
  B-5406: the reset form on `/reset` crashed its LiveView when the address had
  an account, and answered normally when it had none. The page must answer both
  the same way.
  """
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  @form "form[action='/auth/user/password/reset_request']"

  defp request_reset(conn, email) do
    {:ok, view, _html} = live(conn, "/reset")

    view
    |> form(@form, %{"user" => %{"email" => email}})
    |> render_submit()

    # The component hands the notice to the parent LiveView, so read the page
    # after the submit, not the submit's own reply.
    html = render(view)
    {view, html}
  end

  defp notice(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[role='alert']")
    |> LazyHTML.text()
    |> String.trim()
  end

  test "an existing and an unknown address get the same notice", %{conn: conn} do
    user = create_user()

    {known_view, known_html} = request_reset(conn, to_string(user.email))
    {unknown_view, unknown_html} = request_reset(conn, "nobody@example.invalid")

    assert notice(known_html) != ""
    assert notice(known_html) == notice(unknown_html)

    for view <- [known_view, unknown_view] do
      assert has_element?(view, @form)
      refute has_element?(view, "#{@form} input[type='email'][value]")
    end
  end
end

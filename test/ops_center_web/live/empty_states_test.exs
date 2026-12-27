defmodule OpsCenterWeb.EmptyStatesTest do
  @moduledoc """
  B-5395: on a blank installation every list says, in one plain sentence,
  that it is empty and what to do next (docs/glossary.md, rule 7).
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    %{conn: log_in_user_confirmed(conn, create_admin())}
  end

  # {page, id of the empty state, how it starts, link it offers (or nil)}
  @pages [
    {"/servers", "#servers-empty", "No servers yet.", "a[href^='https://github.com/']"},
    {"/servers?tab=vms", "#vms-empty", "No VMs yet.", "a[href='/missions']"},
    {"/databases", "#databases-empty", "No databases yet.", "a[href='/missions']"},
    {"/deployments", "#deployments-empty", "No deployments yet.", "a[href='/missions']"},
    {"/secrets", "#secrets-empty", "No secrets yet.", nil},
    {"/incidents", "#incidents-empty", "No incidents.", nil},
    {"/reboot-waves", "#reboot-waves-empty", "No reboot wave has run yet.", nil},
    {"/cost-allocation", "#cost-empty", "No usage recorded", nil}
  ]

  for {path, id, start, link} <- @pages do
    test "#{path} says what is missing and what to do next", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path))

      assert has_element?(view, unquote(id)), "#{unquote(path)}: no #{unquote(id)}"

      text =
        view
        |> element(unquote(id))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()

      assert String.starts_with?(text, unquote(start)), "#{unquote(path)}: #{inspect(text)}"
      refute text =~ "//"
      refute text == String.upcase(text)
      # More than the bare fact: a second sentence or a link.
      assert String.length(text) > String.length(unquote(start))

      if unquote(link) do
        assert has_element?(view, "#{unquote(id)} #{unquote(link)}")
      end
    end
  end

  test "Secrets: the environment variables tab points at Missions when there are none", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/secrets")
    render_click(view, "change_tab", %{"tab" => "bindings"})

    assert has_element?(view, "#bindings-no-missions a[href='/missions']")
    refute render(view) =~ "Create a mission first"
  end
end

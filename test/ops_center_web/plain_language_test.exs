defmodule OpsCenterWeb.PlainLanguageTest do
  @moduledoc """
  B-5402: one word per concept (docs/glossary.md), and the sidebar label is
  the page title.

  Every page the sidebar links to is rendered as an admin. Its title must
  equal the sidebar label, and its title and subtitle must not use a retired
  term, a ticket number or a "//" separator. The body of each page is swept
  later (B-5402 step 6, after the navigation and mission page work); that
  sweep extends the checks here to the whole page.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenterWeb.Nav

  # The glossary's retire column (docs/glossary.md), as words that must not
  # appear in a title, subtitle or sidebar label.
  @retired ~w(
    Node Nodes Container Containers Fabrication Datastore Datastores
    Vault Vaults Operator Operators Clearance Passphrase Disconnect
    ProjectIntent BuildArtifact SIGINT
  ) ++ ["Strike Op", "Signal Intel", "Crypto Key", "Sys Config", "Threat Detection"]

  defp admin_conn(conn), do: log_in_user(conn, Factory.create!(:admin))

  defp core_items(user) do
    data = %{projects: [], statuses: %{}, approvals_count: 0, addons: []}

    for s <- Nav.sections(user, data), s.id != :missions, i <- s.items, do: i
  end

  defp text(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "sidebar" do
    test "labels are glossary terms" do
      labels = Enum.map(core_items(%{platform_role: :admin}), & &1.label)

      for label <- labels, term <- @retired do
        refute label =~ ~r/\b#{term}\b/, "sidebar label #{inspect(label)} uses #{term}"
      end

      for expected <- [
            "Servers",
            "Databases",
            "Logs",
            "Deployments",
            "Audit",
            "Secrets",
            "Host security",
            "Users",
            "System settings",
            "Account"
          ] do
        assert expected in labels, "sidebar lacks #{expected}"
      end
    end

    test "every label comes from Nav.title/1" do
      for item <- core_items(%{platform_role: :admin}) do
        assert item.label == Nav.title(item.id)
      end
    end
  end

  describe "the browser tab title" do
    test "is the page title and the product name, without //", %{conn: conn} do
      html = conn |> admin_conn() |> get("/servers") |> html_response(200)

      # Browsers collapse whitespace in a document title, as this does.
      assert [title] = text(html, "head title")
      assert String.replace(title, ~r/\s+/, " ") == "Servers · OpsCenter"
    end
  end

  describe "each sidebar page" do
    test "has the sidebar label as its title and a plain subtitle", %{conn: conn} do
      conn = admin_conn(conn)

      checked =
        for item <- core_items(%{platform_role: :admin}) do
          {:ok, view, html} = live(conn, item.href)

          # The browser tab (and history, bookmarks) says the same.
          assert page_title(view) == "#{item.label} · OpsCenter",
                 "#{item.href}: page_title #{inspect(page_title(view))} is not the sidebar label #{inspect(item.label)}"

          # The first h1 inside the page content (the sidebar has none).
          [title | _] = text(html, "main h1")

          # page_header upcases until ops-center-ui 1.2.0 (B-5403); compare
          # case-insensitively until then.
          assert String.downcase(title) == String.downcase(item.label),
                 "#{item.href}: title #{inspect(title)} is not the sidebar label #{inspect(item.label)}"

          subtitles = text(html, "main h1 ~ p, main div:has(> div > h1) > p")

          for t <- [title | subtitles], t != "" do
            refute t =~ "//", "#{item.href}: #{inspect(t)} uses //"
            refute t =~ ~r/\bB-\d+/, "#{item.href}: #{inspect(t)} shows a ticket number"

            for term <- @retired do
              refute t =~ ~r/\b#{term}\b/i, "#{item.href}: #{inspect(t)} uses #{term}"
            end
          end

          subtitles
        end

      # The subtitle selector must keep finding subtitles, or the checks
      # above pass on nothing.
      assert checked |> List.flatten() |> length() >= 15
    end
  end
end

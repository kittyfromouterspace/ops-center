defmodule OpsCenterWeb.MissionConfigEditTest do
  # B-270: editing a project's additional domains through MissionLive Settings
  # must persist. The original report ("domains don't save") was traced to a
  # swallowed update error, not a broken binding — these tests guard the real
  # round-trip and that update failures are now surfaced rather than hidden.
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Agent.ProjectWebhook
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.FirecrackerManager

  test "editing additional domains in Settings persists to the project", %{conn: conn} do
    admin = Factory.create!(:admin)

    project =
      Factory.create!(:project, %{
        name: "Domains Edit Mission",
        slug: "domains-edit-mission",
        domain: "primary.example.com",
        domains: ["old.example.com"]
      })

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/missions/#{project.slug}?tab=settings")

    # B-3314: settings team data (members/users) loads in the background.
    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)

    # Open the edit-config form (it is hidden until the operator clicks edit).
    view |> element("button[phx-click=show_edit_config]") |> render_click()

    html =
      view
      |> form(~s(form[phx-submit="update_config"]),
        config: %{
          "domain" => project.domain,
          "domains" => "alpha.example.com\nbeta.example.com"
        }
      )
      |> render_submit()

    assert html =~ "MISSION CONFIG UPDATED"

    updated = Project.get!(project.id, authorize?: false)
    assert updated.domains == ["alpha.example.com", "beta.example.com"]
    # primary domain unchanged, and the edit did not wipe it
    assert updated.domain == "primary.example.com"
  end

  test "clearing the additional-domains textarea persists an empty list", %{conn: conn} do
    admin = Factory.create!(:admin)

    project =
      Factory.create!(:project, %{
        name: "Domains Clear Mission",
        slug: "domains-clear-mission",
        domain: "primary2.example.com",
        domains: ["one.example.com", "two.example.com"]
      })

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/missions/#{project.slug}?tab=settings")

    # B-3314: settings team data (members/users) loads in the background.
    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)

    view |> element("button[phx-click=show_edit_config]") |> render_click()

    view
    |> form(~s(form[phx-submit="update_config"]),
      config: %{"domain" => project.domain, "domains" => ""}
    )
    |> render_submit()

    updated = Project.get!(project.id, authorize?: false)
    assert updated.domains == []
  end

  describe "Discord webhook (a credential: stored encrypted, never rendered)" do
    @url "https://discord.com/api/webhooks/987/very-secret-token"

    setup %{conn: conn} do
      admin = Factory.create!(:admin)
      project = Factory.create!(:project, %{name: "Webhook Mission", slug: "webhook-mission"})

      {:ok, view, _html} =
        conn
        |> log_in_user(admin)
        |> live(~p"/missions/#{project.slug}?tab=settings")

      # B-3314: settings team data (members/users) loads in the background.
      OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)

      {:ok, view: view, project: project}
    end

    defp open_form(view), do: view |> element("button[phx-click=show_edit_config]") |> render_click()

    # Opens the edit form and submits it (the form closes again on save).
    defp submit(view, project, extra) do
      open_form(view)

      view
      |> form(~s(form[phx-submit="update_config"]),
        config: Map.merge(%{"domain" => project.domain || ""}, extra)
      )
      |> render_submit()
    end

    test "a new URL is stored as a secret, off the project row", %{view: view, project: project} do
      submit(view, project, %{"discord_webhook_url" => @url})

      assert ProjectWebhook.url(project.slug) == @url
      assert Project.get!(project.id, authorize?: false).discord_webhook_url == nil
    end

    test "the form never renders the stored URL, and blank keeps it", %{
      view: view,
      project: project
    } do
      submit(view, project, %{"discord_webhook_url" => @url})

      html = open_form(view)
      refute html =~ "very-secret-token"
      assert html =~ "stored encrypted"

      view
      |> form(~s(form[phx-submit="update_config"]),
        config: %{"domain" => project.domain || "", "discord_webhook_url" => ""}
      )
      |> render_submit()

      assert ProjectWebhook.url(project.slug) == @url
    end

    test "the remove checkbox deletes it", %{view: view, project: project} do
      submit(view, project, %{"discord_webhook_url" => @url})
      submit(view, project, %{"discord_webhook_url" => "", "discord_webhook_clear" => "true"})

      assert ProjectWebhook.url(project.slug) == nil
    end
  end

  # B-5396: memory -5, port 99999 and a health path without a slash were
  # saved. The resource refuses them and the page says which and why.
  test "impossible sizes, port and health path are refused with the reason", %{conn: conn} do
    admin = Factory.create!(:admin)
    project = Factory.create!(:project, %{memory_mb: 512, port: 4000, health_path: "/health"})

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/missions/#{project.slug}?tab=settings")

    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)
    view |> element("button[phx-click=show_edit_config]") |> render_click()

    html =
      view
      |> form(~s(form[phx-submit="update_config"]),
        config: %{
          "domain" => project.domain,
          "memory_mb" => "-5",
          "port" => "99999",
          "health_path" => "health"
        }
      )
      |> render_submit()

    assert html =~ "Memory must be 1 or more"
    assert html =~ "Port must be between 1 and 65535"
    assert html =~ "Health path must start with / and contain no spaces"
    # The form stays open with nothing saved.
    assert has_element?(view, ~s(form[phx-submit="update_config"]))

    unchanged = Project.get!(project.id, authorize?: false)
    assert {unchanged.memory_mb, unchanged.port, unchanged.health_path} == {512, 4000, "/health"}
  end

  # B-5396 (ticket comment): with no server configured the field was an
  # empty gap with no explanation.
  test "the target servers field says so when there is nothing to choose", %{conn: conn} do
    saved = Application.get_env(:ops_center, FirecrackerManager, [])

    Application.put_env(
      :ops_center,
      FirecrackerManager,
      Keyword.put(saved, :hosts, %{})
    )

    on_exit(fn ->
      Application.put_env(:ops_center, FirecrackerManager, saved)
    end)

    project = Factory.create!(:project)

    {:ok, view, _html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/missions/#{project.slug}?tab=settings")

    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)
    view |> element("button[phx-click=show_edit_config]") |> render_click()

    assert has_element?(view, "#target-servers-none")
  end

  test "config_error_message/1 renders a real Ash error field-qualified (not swallowed)" do
    # B-270 core fix: the config form used to discard the changeset into a generic
    # "FAILED TO UPDATE CONFIG" flash, so a save that failed on any field looked
    # like a silent no-op. The `{:error, error}` branch now renders this. Feed it a
    # REAL Ash error — a duplicate `slug` (the `unique_slug` identity) — and assert
    # it surfaces the offending field + reason rather than a bare class name.
    Factory.create!(:project, %{name: "Taker", slug: "taken-slug", domain: "taker.example.com"})

    other =
      Factory.create!(:project, %{
        name: "Collider",
        slug: "collider-slug",
        domain: "collider.example.com"
      })

    {:error, error} = Ash.update(other, %{slug: "taken-slug"}, action: :update, authorize?: false)

    message = OpsCenterWeb.MissionLive.config_error_message(error)

    assert message =~ "slug"
    refute message =~ "Ash.Error"
    refute message == ""
  end

  test "setting the mission group in Settings persists to the project", %{conn: conn} do
    admin = Factory.create!(:admin)

    project =
      Factory.create!(:project, %{
        name: "Group Edit Mission",
        slug: "group-edit-mission",
        domain: "primary3.example.com"
      })

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/missions/#{project.slug}?tab=settings")

    # B-3314: settings team data (members/users) loads in the background.
    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)

    view |> element("button[phx-click=show_edit_config]") |> render_click()

    view
    |> form(~s(form[phx-submit="update_config"]),
      config: %{"domain" => project.domain, "mission_group" => "example_app"}
    )
    |> render_submit()

    assert Project.get!(project.id, authorize?: false).mission_group == "example_app"
  end
end

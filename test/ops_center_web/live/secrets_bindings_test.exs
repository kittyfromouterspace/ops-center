defmodule OpsCenterWeb.SecretsBindingsTest do
  @moduledoc """
  B-5396: on the environment variables tab, "Test resolve" showed nothing,
  and a refused name had no message (the create path raised).
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  defp admin_conn(conn) do
    user =
      create_admin()
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
      |> Ash.update!(authorize?: false)

    conn
    |> log_in_user(user)
    |> Plug.Conn.put_session(:totp_verified_at, System.os_time(:second))
  end

  defp bind!(project, name, key) do
    ContainerBinding.create_binding!(
      %{
        project_slug: project.slug,
        env_var_name: name,
        secret_service: "b5396svc",
        secret_key: key
      },
      authorize?: false
    )
  end

  defp open_bindings(conn, project) do
    {:ok, view, _} = live(admin_conn(conn), "/secrets")
    render_click(view, "change_tab", %{"tab" => "bindings"})
    render_click(view, "select_project", %{"slug" => project.slug})
    view
  end

  setup do
    %{project: Factory.create!(:project)}
  end

  test "test resolve lists each variable and whether it resolves, never a value", %{
    conn: conn,
    project: p
  } do
    :ok = Secret.set_secret("b5396svc", "present", "s3cr3t-value", "test", authorize?: false)
    bind!(p, "HAS_SECRET", "present")
    bind!(p, "NO_SECRET", "absent")

    view = open_bindings(conn, p)
    refute has_element?(view, "#resolve-result")

    html = view |> element("#test-resolve") |> render_click()

    assert has_element?(view, "#resolve-result")
    assert has_element?(view, "#resolve-result [data-resolves=true]", "HAS_SECRET")
    assert has_element?(view, "#resolve-result [data-resolves=false]", "NO_SECRET")
    assert has_element?(view, "#resolve-summary", "1 of 2")
    refute html =~ "s3cr3t-value"
  end

  test "test resolve says so when there is nothing to resolve", %{conn: conn, project: p} do
    view = open_bindings(conn, p)
    view |> element("#test-resolve") |> render_click()

    assert has_element?(view, "#resolve-summary", "no active environment variables")
  end

  test "the result goes away when another mission is chosen", %{conn: conn, project: p} do
    other = Factory.create!(:project)
    view = open_bindings(conn, p)
    view |> element("#test-resolve") |> render_click()
    render_click(view, "select_project", %{"slug" => other.slug})

    refute has_element?(view, "#resolve-result")
  end

  test "a refused name keeps the form open and says why", %{conn: conn, project: p} do
    view = open_bindings(conn, p)
    render_click(view, "new_binding", %{})

    render_submit(view, "save_binding", %{
      "binding" => %{
        "env_var_name" => "MY VAR",
        "secret_service" => "b5396svc",
        "secret_key" => "present",
        "description" => ""
      }
    })

    assert has_element?(
             view,
             "#binding-form-error",
             "must contain only letters, digits, underscores and hyphens"
           )

    assert has_element?(view, "#binding-form")
    assert ContainerBinding.list_for_project!(p.slug, authorize?: false) == []
  end
end

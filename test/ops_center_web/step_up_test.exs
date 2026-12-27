defmodule OpsCenterWeb.StepUpTest do
  @moduledoc """
  B-5106: sensitive actions need a TOTP confirmation from the last 10 minutes.
  A script acting as the user (e.g. from a same-origin add-on page, see
  docs/addon-mounts-security.md) then meets a prompt instead of acting
  silently. Users without TOTP must set it up first (owner decision
  2026-12-21).

  B-5393: the prompt is on the page. The refused event is kept on the server
  and runs once the code is confirmed, with the params it came with, so
  nothing typed is lost and the page does not reload.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Swoosh.TestAssertions

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.TOTP
  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenterWeb.MissionLive
  alias OpsCenterWeb.MissionsLive
  alias OpsCenterWeb.SecretsLive
  alias OpsCenterWeb.SecurityLive
  alias OpsCenterWeb.SettingsLive
  alias OpsCenterWeb.StepUp
  alias OpsCenterWeb.UsersLive

  require Ash.Query

  @secret %{"service" => "b5106svc", "key" => "B5106_KEY", "value" => "v", "description" => "d"}
  @prompt "#step-up-prompt"
  @form "#step-up-form"

  defp totp_admin do
    secret = NimbleTOTP.secret()

    user =
      create_admin()
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: secret}, authorize?: false)
      |> Ash.update!(authorize?: false)

    {user, secret}
  end

  defp sign_in(conn, user, verified_at) do
    conn
    |> log_in_user(user)
    |> Plug.Conn.put_session(:totp_verified_at, verified_at)
  end

  defp now, do: System.os_time(:second)
  defp stale, do: now() - 3600

  defp code(secret), do: NimbleTOTP.verification_code(secret)

  defp confirm(view, code) do
    view |> form(@form, %{"code" => code}) |> render_submit()
  end

  defp stored? do
    match?({:ok, %{}}, Secret.get_by_service_and_key("b5106svc", "B5106_KEY", authorize?: false))
  end

  defp page_path(SecretsLive, _), do: "/secrets"
  defp page_path(UsersLive, _), do: "/users"
  defp page_path(SettingsLive, _), do: "/settings"
  defp page_path(SecurityLive, _), do: "/security"
  defp page_path(MissionLive, project), do: "/missions/#{project.slug}"
  # B-5395: adding a mission names the repository whose code will run.
  defp page_path(MissionsLive, _), do: "/missions"

  describe "a guarded action with a stale confirmation" do
    test "is not run, for every guarded event, and the page asks for a code", %{conn: conn} do
      {user, _} = totp_admin()
      project = Factory.create!(:project, %{slug: "b5393-#{System.unique_integer([:positive])}"})

      for {view_module, events} <- StepUp.guarded(),
          event <- events,
          verified_at <- [stale(), nil] do
        {:ok, view, _} = live(sign_in(conn, user, verified_at), page_path(view_module, project))
        refute has_element?(view, @prompt)

        # No handler of these LiveViews accepts empty params: had the event
        # reached one, the LiveView would have crashed.
        html = render_hook(view, event, %{})

        assert has_element?(view, @prompt), "#{inspect(view_module)} #{event}: no prompt"
        assert has_element?(view, "#{@form} input[name='code'][autocomplete='one-time-code']")
        refute html =~ "Identity verified"
        refute_redirected(view)
      end
    end

    test "a correct code runs the kept event once, with its params", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})
      refute stored?()

      confirm(view, code(secret))

      assert stored?()
      refute has_element?(view, @prompt)
      refute_redirected(view)

      # Nothing is kept after it ran: a second confirm has nothing to run.
      "b5106svc"
      |> Secret.get_by_service_and_key!("B5106_KEY", authorize?: false)
      |> Ash.destroy!(authorize?: false)

      render_hook(view, "step_up_confirm", %{"code" => code(secret)})
      refute stored?()
    end

    test "a wrong code keeps the prompt, says so and runs nothing", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})
      confirm(view, "000000")

      assert has_element?(view, "#step-up-error")
      assert has_element?(view, @prompt)
      refute stored?()

      # The event is still kept: the right code runs it.
      confirm(view, code(secret))
      assert stored?()
    end

    test "five wrong codes lock the prompt; a correct code is then refused", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})
      for _ <- 1..5, do: confirm(view, "000000")

      html = confirm(view, code(secret))

      assert html =~ "Too many attempts"
      refute stored?()
    end

    test "cancel runs nothing and forgets the event", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})
      view |> element("#step-up-cancel") |> render_click()

      refute has_element?(view, @prompt)
      refute stored?()

      render_hook(view, "step_up_confirm", %{"code" => code(secret)})
      refute stored?()
    end

    test "a second guarded event replaces the kept one", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => %{@secret | "key" => "B5106_OTHER"}})
      render_hook(view, "save_secret", %{"secret" => @secret})
      confirm(view, code(secret))

      assert stored?()

      assert {:error, _} =
               Secret.get_by_service_and_key("b5106svc", "B5106_OTHER", authorize?: false)
    end

    test "a backup code confirms, once", %{conn: conn} do
      {user, _} = totp_admin()

      BackupCode.create_code!(%{user_id: user.id, code_hash: TOTP.hash_backup_code("abcd2345")},
        authorize?: false
      )

      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")
      render_hook(view, "save_secret", %{"secret" => @secret})
      confirm(view, "abcd2345")
      assert stored?()

      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")
      render_hook(view, "save_secret", %{"secret" => %{@secret | "key" => "B5106_OTHER"}})
      confirm(view, "abcd2345")

      assert has_element?(view, "#step-up-error")

      assert {:error, _} =
               Secret.get_by_service_and_key("b5106svc", "B5106_OTHER", authorize?: false)
    end
  end

  describe "a guarded action with a fresh confirmation" do
    test "from the session runs without a prompt", %{conn: conn} do
      {user, _} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, now() - 60), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})

      assert stored?()
      refute has_element?(view, @prompt)
    end

    test "from an earlier prompt on the page runs without a second prompt", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => %{@secret | "key" => "B5106_FIRST"}})
      confirm(view, code(secret))

      render_hook(view, "save_secret", %{"secret" => @secret})

      assert stored?()
      refute has_element?(view, @prompt)
    end

    test "a confirmation on the page ages like one from sign-in", %{conn: conn} do
      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")
      render_hook(view, "save_secret", %{"secret" => %{@secret | "key" => "B5106_FIRST"}})
      confirm(view, code(secret))

      Application.put_env(:ops_center, :step_up_window_s, -1)
      on_exit(fn -> Application.delete_env(:ops_center, :step_up_window_s) end)

      render_hook(view, "save_secret", %{"secret" => @secret})

      assert has_element?(view, @prompt)
      refute stored?()
    end
  end

  describe "without TOTP" do
    test "a guarded action is refused until TOTP is set up", %{conn: conn} do
      user = create_admin()
      {:ok, view, _} = live(sign_in(conn, user, now()), "/secrets")

      render_hook(view, "save_secret", %{"secret" => @secret})

      {to, flash} = assert_redirect(view)
      assert to == "/security"
      assert flash["error"] =~ "two-factor"
      refute stored?()
    end

    test "on /security the notice appears without leaving the page", %{conn: conn} do
      user = create_user()
      {:ok, view, _} = live(sign_in(conn, user, now()), "/security?tab=api_keys")

      html = view |> element("#personal-api-key-form") |> render_submit(%{"label" => "first"})

      assert html =~ "two-factor"
      refute_redirected(view)
      refute has_element?(view, @prompt)
      assert {:ok, []} = ApiKey.list(actor: user)
    end
  end

  test "an unguarded event is not affected", %{conn: conn} do
    {user, _} = totp_admin()
    {:ok, view, _} = live(sign_in(conn, user, stale()), "/secrets")

    assert is_binary(render_hook(view, "new_secret", %{}))
    refute has_element?(view, @prompt)
  end

  test "the confirm event means nothing on an unguarded page", %{conn: conn} do
    {user, secret} = totp_admin()
    {:ok, view, _} = live(sign_in(conn, user, stale()), "/servers")
    Process.flag(:trap_exit, true)

    # No hook takes it and ServersLive has no such handler (B-5395 made
    # /missions a guarded page).
    ExUnit.CaptureLog.capture_log(fn ->
      assert catch_exit(render_hook(view, "step_up_confirm", %{"code" => code(secret)}))
    end)
  end

  describe "adding a mission (B-5395)" do
    test "is a guarded event" do
      assert "create_mission" in Map.fetch!(StepUp.guarded(), MissionsLive)
    end

    test "with a stale confirmation it waits for a code, then runs with what was typed", %{
      conn: conn
    } do
      {user, secret} = totp_admin()
      server = Factory.create!(:server)
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/missions?new=1")

      view
      |> form("#mission-form", %{
        "mission" => %{
          "name" => "B5395",
          "slug" => "b5395",
          "repo" => "git@github.com:example-org/b5395.git",
          "stack" => "phoenix",
          "branch" => "main",
          "target_servers" => [server.name]
        }
      })
      |> render_submit()

      assert has_element?(view, @prompt)

      assert {:ok, nil} =
               Project.by_slug("b5395",
                 authorize?: false,
                 not_found_error?: false
               )

      confirm(view, code(secret))

      assert {:ok, %{name: "B5395"}} =
               Project.by_slug("b5395", authorize?: false)
    end
  end

  describe "acceptance (B-5393)" do
    test "registering an add-on with a stale confirmation needs one code and no retyping", %{
      conn: conn
    } do
      # The add-on check goes to a stub, as in OpsCenterWeb.AddonsSettingsTest.
      saved = Application.fetch_env(:ops_center, :addon_http_opts)
      Req.Test.set_req_test_to_shared()
      Application.put_env(:ops_center, :addon_http_opts, plug: {Req.Test, __MODULE__.Addon})

      Req.Test.stub(__MODULE__.Addon, fn conn ->
        Req.Test.json(conn, %{"slug" => "b5393", "name" => "B5393"})
      end)

      on_exit(fn ->
        Req.Test.set_req_test_to_private()
        OpsCenter.Addons.reset_cache()

        case saved do
          {:ok, value} -> Application.put_env(:ops_center, :addon_http_opts, value)
          :error -> Application.delete_env(:ops_center, :addon_http_opts)
        end
      end)

      registered? = fn -> Enum.any?(OpsCenter.Addons.all(), &(&1.slug == "b5393")) end

      {user, secret} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/settings")

      view
      |> form("#addon-form", %{
        addon: %{
          slug: "b5393",
          name: "B5393",
          base_url: "http://b5393.test",
          token: "a-core-token"
        }
      })
      |> render_submit()

      assert has_element?(view, @prompt)
      refute registered?.()

      confirm(view, code(secret))

      assert registered?.()

      assert Enum.find(OpsCenter.Addons.all(), &(&1.slug == "b5393")).base_url ==
               "http://b5393.test"

      refute has_element?(view, @prompt)
      refute_redirected(view)
    end

    test "a new user enables 2FA and creates an API key in one visit, with no further prompt", %{
      conn: conn
    } do
      user = create_user()
      {:ok, view, _} = live(sign_in(conn, user, nil), "/security?tab=security")

      render_click(view, "start_setup", %{})
      secret = :sys.get_state(view.pid).socket.assigns.totp_secret
      render_hook(view, "verify_setup", %{"code" => code(secret)})
      render_click(view, "confirm_backup_codes", %{})

      render_patch(view, "/security?tab=api_keys")
      view |> element("#personal-api-key-form") |> render_submit(%{"label" => "first key"})

      assert has_element?(view, "#new-api-key")
      refute has_element?(view, @prompt)
      assert {:ok, [%{label: "first key"}]} = ApiKey.list(actor: user)
    end

    test "after enabling 2FA the page checks disable against the new secret", %{conn: conn} do
      user = create_user()
      {:ok, view, _} = live(sign_in(conn, user, nil), "/security?tab=security")

      render_click(view, "start_setup", %{})
      secret = :sys.get_state(view.pid).socket.assigns.totp_secret
      render_hook(view, "verify_setup", %{"code" => code(secret)})
      render_click(view, "confirm_backup_codes", %{})

      render_click(view, "disable_2fa", %{})
      render_hook(view, "confirm_disable", %{"code" => code(secret)})

      refute Ash.get!(User, user.id, authorize?: false).totp_enabled
    end

    test "inviting an operator completes after one code entry", %{conn: conn} do
      {user, secret} = totp_admin()
      assert_email_sent()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/users")
      email = "b5393-invited@example.com"

      render_click(view, "show_invite", %{})

      view
      |> form("form[phx-submit='create_user']", %{
        "invite" => %{"email" => email, "role" => "admin"}
      })
      |> render_submit()

      assert has_element?(view, @prompt)
      refute_email_sent()

      confirm(view, code(secret))

      invited = User |> Ash.Query.filter(email == ^email) |> Ash.read_one!(authorize?: false)
      assert invited.platform_role == :admin
      refute has_element?(view, @prompt)
    end

    test "a role changes on Save, not on select, and after one code entry", %{conn: conn} do
      {user, secret} = totp_admin()
      other = create_user()
      {:ok, view, _} = live(sign_in(conn, user, stale()), "/users")

      render_click(view, "toggle_edit", %{"id" => other.id})
      form = form(view, "#user-role-form-#{other.id}", %{"role" => "admin"})

      # Choosing a role in the select sends nothing: the form has no change event.
      refute has_element?(view, "#user-role-form-#{other.id}[phx-change]")

      render_submit(form)
      assert has_element?(view, @prompt)
      assert Ash.get!(User, other.id, authorize?: false).platform_role == :user

      confirm(view, code(secret))
      assert Ash.get!(User, other.id, authorize?: false).platform_role == :admin
    end
  end

  describe "/security tabs" do
    test "the tab is part of the address", %{conn: conn} do
      {user, _} = totp_admin()
      {:ok, view, _} = live(sign_in(conn, user, now()), "/security?tab=api_keys")
      assert has_element?(view, "#personal-api-key-form")

      view |> element("button[role='tab']", "ACTIVITY LOG") |> render_click()
      assert_patch(view, "/security?tab=activity")

      {:ok, view, _} = live(sign_in(conn, user, now()), "/security?tab=nonsense")
      refute has_element?(view, "#personal-api-key-form")
    end
  end

  test "every guarded event exists in its LiveView" do
    for {view, events} <- StepUp.guarded(), event <- events do
      source = File.read!(view.module_info(:compile)[:source])
      assert source =~ ~s(handle_event("#{event}"), "#{inspect(view)} has no #{event}"
    end
  end
end

defmodule OpsCenterWeb.ConfirmationsTest do
  @moduledoc """
  B-5399: a destructive or disruptive action asks first, and the question
  names what it acts on. Only the actions that fit the current status are
  offered. A failure is reported in words.

  The confirmation is `data-confirm` on the control: the browser asks before
  the event is sent, so it always comes before the step-up prompt.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.Vm
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem

  defp admin_conn(conn) do
    admin = create_admin(%{platform_role: :admin})
    {log_in_user_confirmed(conn, admin), admin}
  end

  defp confirm_text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-confirm")
    |> List.first()
  end

  defp vm!(status) do
    n = System.unique_integer([:positive])

    Vm
    |> Ash.Changeset.for_create(
      :create,
      %{name: "vm-b5399-#{n}", vm_id: "vm-#{n}", status: status},
      authorize?: false
    )
    |> Ash.create!()
  end

  describe "server" do
    test "an online server offers drain only, with a confirmation naming it", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      server = Factory.create!(:server, %{})
      {:ok, view, _} = live(conn, ~p"/servers/#{server.id}")

      assert confirm_text(view, "#server-drain") =~ server.name
      refute has_element?(view, "#server-bring-online")
    end

    test "after draining, bring online is offered instead", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      server = Factory.create!(:server, %{})
      {:ok, view, _} = live(conn, ~p"/servers/#{server.id}")

      view |> element("#server-drain") |> render_click()

      assert Ash.get!(Server, server.id, authorize?: false).status == :draining
      refute has_element?(view, "#server-drain")
      assert confirm_text(view, "#server-bring-online") =~ server.name
    end
  end

  describe "VM" do
    test "a running VM offers stop and restart, each with a confirmation naming it", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      vm = vm!(:running)
      {:ok, view, _} = live(conn, ~p"/vms/#{vm.id}")

      assert confirm_text(view, "#vm-stop") =~ vm.name
      assert confirm_text(view, "#vm-restart") =~ vm.name
      refute has_element?(view, "#vm-start")
    end

    test "a stopped VM offers start only", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      vm = vm!(:stopped)
      {:ok, view, _} = live(conn, ~p"/vms/#{vm.id}")

      assert confirm_text(view, "#vm-start") =~ vm.name
      refute has_element?(view, "#vm-stop")
      refute has_element?(view, "#vm-restart")
    end

    test "a failed action is reported in words", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      vm = vm!(:stopped)
      {:ok, view, _} = live(conn, ~p"/vms/#{vm.id}")

      html = render_click(view, "start_vm", %{})

      refute html =~ "Failed: "
      refute html =~ "{:"
      refute html =~ "%{"
    end
  end

  describe "backups" do
    test "running a backup asks first", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      {:ok, view, _} = live(conn, ~p"/databases?tab=backups")

      assert confirm_text(view, "#backup-run") =~ "backup"
    end
  end

  describe "secrets" do
    test "disabling a secret asks first, names it, and says what happened", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      {:ok, view, _} = live(conn, ~p"/secrets")

      render_hook(view, "save_secret", %{
        "secret" => %{
          "service" => "b5399svc",
          "key" => "API_TOKEN",
          "value" => "placeholder",
          "description" => ""
        }
      })

      html = render(view)
      [id] = Regex.run(~r/id="secret-toggle-([0-9a-f-]+)"/, html, capture: :all_but_first)

      text = confirm_text(view, "#secret-toggle-#{id}")
      assert text =~ "b5399svc"
      assert text =~ "API_TOKEN"

      html = view |> element("#secret-toggle-#{id}") |> render_click()
      assert html =~ "is disabled"

      # Enabling again is not disruptive: no confirmation.
      assert is_nil(confirm_text(view, "#secret-toggle-#{id}"))
    end
  end

  describe "ticket" do
    defp ticket!(status) do
      number = "B-#{90_000 + System.unique_integer([:positive])}"

      {:ok, _} =
        Factory.create_ticket(
          %{number: number, title: "Confirm me", impact: 1, complexity: 1, status: status},
          authorize?: false
        )

      number
    end

    test "an open ticket offers supersede and defer, confirmed, and not reopen", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      number = ticket!(:open)
      {:ok, view, _} = live(conn, ~p"/backlog/#{number}")

      assert confirm_text(view, "#ticket-supersede") =~ number
      assert confirm_text(view, "#ticket-defer") =~ number
      refute has_element?(view, "#ticket-reopen")
    end

    test "a deferred ticket offers reopen, confirmed, and not defer", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      number = ticket!(:deferred)
      {:ok, view, _} = live(conn, ~p"/backlog/#{number}")

      assert confirm_text(view, "#ticket-reopen") =~ number
      refute has_element?(view, "#ticket-defer")
    end

    test "defer says what happened", %{conn: conn} do
      {conn, _} = admin_conn(conn)
      number = ticket!(:open)
      {:ok, view, _} = live(conn, ~p"/backlog/#{number}")

      assert view |> element("#ticket-defer") |> render_click() =~ "#{number} is deferred"
    end
  end

  describe "notifications" do
    test "reset asks first", %{conn: conn} do
      user = create_user()
      conn = log_in_user(conn, user)
      {:ok, view, _} = live(conn, ~p"/notifications")

      view
      |> form("#pref-default", %{"min_tier" => "page", "categories" => ["availability"]})
      |> render_submit()

      [row] = Ash.read!(NotificationPreference, actor: user)

      assert confirm_text(view, "#pref-reset-#{row.id}") =~ "default"
    end
  end
end

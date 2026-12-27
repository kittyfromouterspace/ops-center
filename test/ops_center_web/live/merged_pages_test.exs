defmodule OpsCenterWeb.MergedPagesTest do
  @moduledoc """
  B-5397: pages merged into tabs. Each tab is a URL (`?tab=`), shows what
  the old page showed, and the tab bar links every tab of the page.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Factory
  alias OpsCenter.PubSub.Broadcaster

  setup %{conn: conn}, do: %{conn: log_in_user(conn, Factory.create!(:admin))}

  defp tab_links(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(~s(nav[aria-label="Tabs"] a))
    |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> hd()))
  end

  describe "Servers" do
    test "has Servers, VMs and Services tabs", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/servers")
      assert tab_links(html) == ["/servers", "/servers?tab=vms", "/servers?tab=services"]
    end

    test "the VMs tab lists the VMs that send heartbeats", %{conn: conn} do
      project = Factory.create!(:project, %{name: "Web shop", slug: "web-shop"})
      server = Factory.create!(:server, %{name: "vm-host-7"})
      Factory.heartbeat!(project, server, %{vm_name: "web-shop-7", observed_ip: "172.20.1.7"})

      {:ok, view, html} = live(conn, "/servers?tab=vms")
      assert html =~ "web-shop-7"
      assert html =~ "vm-host-7"
      assert html =~ "172.20.1.7"
      refute has_element?(view, "#vms-empty")
      assert has_element?(view, ~s(#vms a[href="/missions/web-shop"]))
    end

    test "the VMs tab does not list the retired vms table", %{conn: conn} do
      OpsCenter.Domain.Vm
      |> Ash.Changeset.for_create(:create, %{name: "legacy-vm-7", vm_id: "vm-7", status: :running})
      |> Ash.create!(authorize?: false)

      {:ok, view, html} = live(conn, "/servers?tab=vms")
      refute html =~ "legacy-vm-7"
      assert has_element?(view, "#vms-empty")
    end

    test "the VMs tab follows heartbeats", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/servers?tab=vms")
      assert has_element?(view, "#vms-empty")

      project = Factory.create!(:project)
      Factory.heartbeat!(project, Factory.create!(:server), %{vm_name: "late-vm-1"})
      Broadcaster.broadcast(:replicas, %{event: :heartbeat, project_id: project.id})
      assert render(view) =~ "late-vm-1"

      # Within the pause the next heartbeat waits for the scheduled read.
      Factory.heartbeat!(project, Factory.create!(:server), %{vm_name: "late-vm-2"})
      Broadcaster.broadcast(:replicas, %{event: :heartbeat, project_id: project.id})
      refute render(view) =~ "late-vm-2"

      send(view.pid, :reload_vms)
      assert render(view) =~ "late-vm-2"
    end

    test "the server page shows and counts the VMs of that server only", %{conn: conn} do
      project = Factory.create!(:project)
      server = Factory.create!(:server)
      Factory.heartbeat!(project, server, %{vm_name: "mine-1"})
      Factory.heartbeat!(project, Factory.create!(:server), %{vm_name: "theirs-1"})

      {:ok, view, _html} = live(conn, "/servers/#{server.id}")
      assert view |> element("#server-vm-count") |> render() =~ "1"

      html = render_click(view, "change_tab", %{"tab" => "vms"})
      assert html =~ "mine-1"
      refute html =~ "theirs-1"
    end

    test "the Services tab shows the cluster mesh and capacity per server", %{conn: conn} do
      Factory.create!(:server, %{name: "cap-host-1"})

      {:ok, view, _html} = live(conn, "/servers?tab=services")
      html = render(view)

      assert html =~ "Cluster mesh"
      assert html =~ "Capacity"
      assert html =~ "cap-host-1"
    end

    test "switching tabs patches the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/servers")
      view |> element(~s(nav[aria-label="Tabs"] a[href="/servers?tab=vms"])) |> render_click()
      assert_patch(view, "/servers?tab=vms")
    end
  end

  describe "Databases" do
    test "the Backups tab lists backups", %{conn: conn} do
      {:ok, _} =
        OpsCenter.Domain.Backup
        |> Ash.Changeset.for_create(:create, %{
          backup_type: :full,
          database_name: "orders_db",
          status: :completed,
          started_at: DateTime.utc_now()
        })
        |> Ash.create(authorize?: false)

      {:ok, _view, html} = live(conn, "/databases?tab=backups")
      assert tab_links(html) == ["/databases", "/databases?tab=backups"]
      assert html =~ "orders_db"
    end
  end

  describe "Deployments" do
    test "has History and Builds tabs; Builds shows the build queue", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/deployments?tab=builds")
      assert tab_links(html) == ["/deployments", "/deployments?tab=builds"]
      assert html =~ "Build queue"
    end
  end

  describe "Logs" do
    test "the Findings tab lists findings and links each to its detail", %{conn: conn} do
      {:ok, finding} =
        LogFinding.create(
          %{
            rule_name: :cron_not_run,
            scope_key: "alpha",
            severity: :warning,
            message: "Cron alpha missed"
          },
          authorize?: false
        )

      {:ok, _view, html} = live(conn, "/logs?tab=findings")
      assert tab_links(html) == ["/logs", "/logs?tab=findings"]
      assert html =~ "Cron alpha missed"
      assert html =~ ~s(href="/log-analysis/#{finding.id}")
    end

    test "an old finding link goes to the finding's page", %{conn: conn} do
      assert redirected_to(get(conn, "/log-analysis?id=abc"), 301) == "/log-analysis/abc"
    end

    test "the finding page links back to the Findings tab", %{conn: conn} do
      {:ok, finding} =
        LogFinding.create(
          %{
            rule_name: :cron_not_run,
            scope_key: "beta",
            severity: :info,
            message: "Cron beta late"
          },
          authorize?: false
        )

      {:ok, _view, html} = live(conn, "/log-analysis/#{finding.id}")
      assert html =~ "Cron beta late"
      assert html =~ ~s(href="/logs?tab=findings")
    end
  end

  describe "Alerts" do
    test "has Alerts and Health checks tabs", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/alerts")
      assert tab_links(html) == ["/alerts", "/alerts?tab=situations", "/alerts?tab=checks"]
      assert html =~ "Alert board"
    end

    test "the Health checks tab shows checks", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/alerts?tab=checks")
      assert html =~ "Health checks"
    end

    test "Mission Control links to Alerts", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/")
      assert html =~ ~s(href="/alerts")
    end
  end

  describe "Audit" do
    test "is at /audit", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/audit")
      assert html =~ "Audit"
    end
  end
end

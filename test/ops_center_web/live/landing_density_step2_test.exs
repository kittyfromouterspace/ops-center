defmodule OpsCenterWeb.LandingDensityStep2Test do
  @moduledoc """
  B-5404 step 2: Drift answers "does what runs match what should run?";
  platform component checks move to Platform health; Audit lists Drift
  dispatches beside approved actions; the Needs-you links land on filtered
  lists.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory

  defp admin_conn(conn), do: log_in_user(conn, Factory.create!(:admin))

  defp intent!(project, server, attrs \\ %{}) do
    ProjectIntent
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{project_id: project.id, desired_version: "v2", replica_servers: [server.name]},
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!()
  end

  describe "Drift" do
    test "the table has eight columns", %{conn: conn} do
      p = Factory.create!(:project)
      s = Factory.create!(:server)
      intent!(p, s)

      {:ok, view, _} = conn |> admin_conn() |> live(~p"/drift?filter=all")

      headers =
        view
        |> element("#drift-table thead")
        |> render()
        |> then(&Regex.scan(~r/<th[^>]*>\s*([^<]+?)\s*<\/th>/, &1))
        |> Enum.map(fn [_, h] -> h end)

      assert headers == [
               "Mission",
               "Server",
               "Desired",
               "Running",
               "Health",
               "Swap",
               "Last seen",
               "Actions"
             ]
    end

    test "the reconciler decision and resources sit in the row detail", %{conn: conn} do
      p = Factory.create!(:project)
      s = Factory.create!(:server)
      intent!(p, s)

      {:ok, view, _} = conn |> admin_conn() |> live(~p"/drift?filter=all")
      assert has_element?(view, "#drift-table details summary")
      assert has_element?(view, "#drift-table details", "Reconciler")
    end

    test "shows drift only by default; paused and all are filters", %{conn: conn} do
      s = Factory.create!(:server)
      drifting = Factory.create!(:project)
      intent!(drifting, s)
      in_sync = Factory.create!(:project)
      intent!(in_sync, s)
      Factory.heartbeat!(in_sync, s, observed_version: "v2")
      paused = Factory.create!(:project)
      intent!(paused, s, %{paused: true})

      conn = admin_conn(conn)

      {:ok, view, _} = live(conn, ~p"/drift")
      assert has_element?(view, "#drift-table", drifting.slug)
      refute has_element?(view, "#drift-table", in_sync.slug)
      refute has_element?(view, "#drift-table", paused.slug)

      {:ok, view, _} = live(conn, ~p"/drift?filter=paused")
      assert has_element?(view, "#drift-table", paused.slug)
      refute has_element?(view, "#drift-table", drifting.slug)

      {:ok, view, _} = live(conn, ~p"/drift?filter=all")
      for p <- [drifting, in_sync, paused], do: assert(has_element?(view, "#drift-table", p.slug))
    end

    test "platform panels and the Databases panel are gone", %{conn: conn} do
      {:ok, view, html} = conn |> admin_conn() |> live(~p"/drift")
      refute has_element?(view, "#cron-edge-rules")
      refute has_element?(view, "#cron-file-drift")
      refute html =~ ">Databases<"
      assert has_element?(view, ~s(a[href="/platform"]))
    end

    test "times roll over to days", %{conn: conn} do
      p = Factory.create!(:project)
      s = Factory.create!(:server)
      intent!(p, s)
      Factory.heartbeat!(p, s, last_heartbeat_at: DateTime.shift(DateTime.utc_now(), day: -3))

      {:ok, view, _} = conn |> admin_conn() |> live(~p"/drift?filter=all")
      assert render(element(view, "#drift-table")) =~ "3 days ago"
    end
  end

  describe "Platform health" do
    test "shows the platform component checks to fleet operators", %{conn: conn} do
      {:ok, view, html} = conn |> admin_conn() |> live(~p"/platform")
      assert html =~ "Platform health"
      assert has_element?(view, "#cron-edge-rules")
      assert has_element?(view, "#cron-file-drift")
    end

    test "is in the sidebar under Infrastructure" do
      user = Factory.create!(:admin)

      infra =
        Enum.find(
          OpsCenterWeb.Nav.sections(user, OpsCenterWeb.Nav.load(user)),
          &(&1.id == :infrastructure)
        )

      assert "/platform" in Enum.map(infra.items, & &1.href)
    end
  end

  describe "Audit" do
    setup do
      admin = Factory.create!(:admin)
      p = Factory.create!(:project)
      s = Factory.create!(:server)

      ok =
        OperatorAction
        |> Ash.Changeset.for_create(
          :record,
          %{
            action_type: :start_vm,
            project_id: p.id,
            server_id: s.id,
            reason: "stuck after reboot",
            actor_id: admin.id,
            actor_email: to_string(admin.email)
          },
          authorize?: false
        )
        |> Ash.create!()
        |> Ash.Changeset.for_update(:update_outcome, %{outcome: :ok}, authorize?: false)
        |> Ash.update!()

      failed =
        OperatorAction
        |> Ash.Changeset.for_create(
          :record,
          %{
            action_type: :stop_vm,
            project_id: p.id,
            server_id: s.id,
            reason: "wrong version",
            actor_id: admin.id,
            actor_email: to_string(admin.email)
          },
          authorize?: false
        )
        |> Ash.create!()
        |> Ash.Changeset.for_update(
          :update_outcome,
          %{outcome: :error, outcome_reason: "timeout"},
          authorize?: false
        )
        |> Ash.update!()

      %{admin: admin, project: p, server: s, ok: ok, failed: failed}
    end

    test "lists Drift dispatches with who, target, reason and result",
         %{conn: conn, admin: admin} = ctx do
      {:ok, view, _} = conn |> log_in_user(admin) |> live(~p"/audit")

      assert has_element?(view, "#operator-action-#{ctx.ok.id}", "Start VM")
      assert has_element?(view, "#operator-action-#{ctx.ok.id}", ctx.project.slug)
      assert has_element?(view, "#operator-action-#{ctx.ok.id}", ctx.server.name)
      assert has_element?(view, "#operator-action-#{ctx.ok.id}", "stuck after reboot")
      assert has_element?(view, "#operator-action-#{ctx.ok.id}", to_string(admin.email))
      refute render(view) =~ "No actions have been dispatched yet."
    end

    test "filter=failed shows only what failed", %{conn: conn, admin: admin} = ctx do
      {:ok, view, _} = conn |> log_in_user(admin) |> live(~p"/audit?filter=failed")
      assert has_element?(view, "#operator-action-#{ctx.failed.id}", "timeout")
      refute has_element?(view, "#operator-action-#{ctx.ok.id}")
    end
  end

  describe "Needs-you filters" do
    test "incidents open on the unreviewed filter", %{conn: conn} do
      {:ok, view, _} = conn |> admin_conn() |> live(~p"/incidents?filter=unreviewed")
      assert has_element?(view, ~s(button.btn-active[phx-value-filter="draft"]))
    end
  end
end

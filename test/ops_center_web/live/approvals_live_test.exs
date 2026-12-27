defmodule OpsCenterWeb.ApprovalsLiveTest do
  @moduledoc """
  B-5057: core's approvals screen. Native proposals are decided through the
  resource's own actions with the human as actor; an installed coding-agent
  service contributes gate cards and held PRs, decided over core's own
  credential with the human named in the body. The service is stubbed with
  Req.Test (shared mode, so the LiveView process sees the stub).
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Factory
  alias OpsCenter.PubSub.Broadcaster

  @svc __MODULE__.Service

  setup do
    admin = Factory.create!(:admin)

    # Restore, never delete: config/test.exs sets a default URL other
    # modules rely on.
    saved =
      for key <- [:coding_agent_url, :coding_agent_token, :coding_agent_http_opts],
          do: {key, Application.fetch_env(:ops_center, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:ops_center, key, v)
          :error -> Application.delete_env(:ops_center, key)
        end
      end
    end)

    %{admin: admin}
  end

  defp propose!(opts \\ []) do
    agent = %{
      platform_role: :mission_user,
      agent_principal: true,
      id: Ash.UUID.generate(),
      email: "ops-agent@example.org"
    }

    alert = Keyword.get_lazy(opts, :alert, fn -> Factory.create!(:alert) end)

    {:ok, created} =
      ActionProposalCreate
      |> Ash.ActionInput.for_action(
        :propose,
        %{
          trigger_type: "alert",
          trigger_id: alert.id,
          proposed_action: "acknowledge it",
          tool_name: "acknowledge_alert",
          tool_args: %{"alert_id" => alert.id}
        },
        actor: agent
      )
      |> Ash.run_action()

    {:ok, proposal} = AgentActionProposal.get(created["proposal_id"], authorize?: false)
    proposal
  end

  # A card goes moot when its alert resolves after the proposal was raised
  # (a proposal against an already-resolved alert is refused at authoring).
  defp resolve!(alert), do: alert |> Ash.Changeset.for_update(:resolve, %{}) |> Ash.update!(authorize?: false)

  defp reload(p), do: elem(AgentActionProposal.get(p.id, authorize?: false), 1)

  # The coding-agent service, stubbed. Every request is reported to the test
  # process as {:svc, method, path, authorization, body}.
  defp service(opts) do
    test = self()
    # Shared so the LiveView process sees the stub; back to private when the
    # test ends, or later tests lose their own per-process stubs.
    Req.Test.set_req_test_to_shared()
    on_exit(&Req.Test.set_req_test_to_private/0)
    Application.put_env(:ops_center, :coding_agent_url, "http://agents.test")
    Application.put_env(:ops_center, :coding_agent_token, "core-svc-token")
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @svc})

    Req.Test.stub(@svc, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)
      [auth | _] = Plug.Conn.get_req_header(conn, "authorization") ++ [nil]
      send(test, {:svc, conn.method, conn.request_path, auth, body})

      case {Keyword.get(opts, :down, false), conn.method, conn.path_info} do
        {true, _, _} ->
          Plug.Conn.send_resp(conn, 503, "down")

        {_, "GET", ["api", "approvals"]} ->
          Req.Test.json(conn, %{cards: Keyword.get(opts, :cards, [])})

        {_, "GET", ["api", "held_prs"]} ->
          Req.Test.json(conn, %{held_prs: Keyword.get(opts, :held, [])})

        {_, "POST", ["api", "approvals", _id, "resolve"]} ->
          Req.Test.json(conn, %{ok: true})

        {_, "POST", ["api", "held_prs", _project, _n, "merge"]} ->
          Req.Test.json(conn, %{merged: true})
      end
    end)
  end

  defp card,
    do: %{
      "approval_id" => "gate-1",
      "session_id" => "run-7",
      "tool" => "fs_write",
      "preview" => "write lib/app.ex",
      "requested_at" => "2026-12-20T09:00:00Z",
      "run" => %{"project_slug" => "shop", "agent_name" => "coder", "branch" => "fix/cart"}
    }

  defp held,
    do: %{
      "project" => "shop",
      "number" => 42,
      "branch" => "fix/cart",
      "title" => "Fix the cart total",
      "reason" => "touches a risk path"
    }

  defp open(conn, user), do: conn |> log_in_user(user) |> live(~p"/approvals")

  test "a non-admin cannot open the page", %{conn: conn} do
    assert {:error, {:redirect, _}} = open(conn, Factory.create!(:user))
  end

  test "lists pending proposals, and says so when there are none", %{conn: conn, admin: admin} do
    {:ok, _view, html} = open(conn, admin)
    assert html =~ "Nothing waiting for approval"

    p = propose!()
    {:ok, view, _html} = open(build_conn(), admin)
    assert has_element?(view, "#proposal-#{p.id}", "acknowledge_alert")
  end

  test "approve needs a reason; with one the proposal is approved by the human", %{
    conn: conn,
    admin: admin
  } do
    p = propose!()
    {:ok, view, _} = open(conn, admin)

    view
    |> form("#proposal-#{p.id} form", %{reason: " "})
    |> render_submit(%{"decision" => "approve"})

    # B-5396: said next to the form it belongs to, not only in a flash.
    assert has_element?(view, "#proposal-#{p.id}-error", "Give a reason")
    assert has_element?(view, ~s(#proposal-#{p.id} input[name="reason"][required]))
    assert reload(p).status == :awaiting_approval

    view
    |> form("#proposal-#{p.id} form", %{reason: "checked"})
    |> render_submit(%{"decision" => "approve"})

    assert reload(p).status == :approved
    assert reload(p).approved_by_email == to_string(admin.email)
    assert has_element?(view, "#approved-#{p.id}")
  end

  test "approve & dispatch executes in one click", %{conn: conn, admin: admin} do
    p = propose!()
    {:ok, view, _} = open(conn, admin)

    view
    |> form("#proposal-#{p.id} form", %{reason: "known noise"})
    |> render_submit(%{"decision" => "approve_dispatch"})

    assert reload(p).status == :executed
    refute has_element?(view, "#proposal-#{p.id}")
  end

  test "an approved proposal can be dispatched from its own list", %{conn: conn, admin: admin} do
    p = propose!()
    {:ok, _} = OpsCenter.Approvals.approve(p.id, "ok", admin)
    {:ok, view, _} = open(conn, admin)

    view |> element("#approved-#{p.id} button", "Dispatch") |> render_click()
    assert reload(p).status == :executed
  end

  # B-5396: Reject with no reason looked as if nothing had happened.
  test "reject with an empty reason says a reason is needed and rejects nothing", %{
    conn: conn,
    admin: admin
  } do
    p = propose!()
    other = propose!()
    {:ok, view, _} = open(conn, admin)

    view
    |> form("#proposal-#{p.id} form", %{reason: ""})
    |> render_submit(%{"decision" => "reject"})

    assert has_element?(view, "#proposal-#{p.id}-error", "Give a reason")
    refute has_element?(view, "#proposal-#{other.id}-error")
    assert reload(p).status == :awaiting_approval

    view
    |> form("#proposal-#{p.id} form", %{reason: "not needed"})
    |> render_submit(%{"decision" => "reject"})

    assert reload(p).status == :rejected
    refute has_element?(view, "#proposal-#{other.id}-error")
  end

  test "reject records the reason", %{conn: conn, admin: admin} do
    p = propose!()
    {:ok, view, _} = open(conn, admin)

    view
    |> form("#proposal-#{p.id} form", %{reason: "not needed"})
    |> render_submit(%{"decision" => "reject"})

    assert %{status: :rejected, approval_reason: "not needed"} = reload(p)
  end

  test "a moot proposal is marked and rejected in one click", %{conn: conn, admin: admin} do
    alert = Factory.create!(:alert)
    p = propose!(alert: alert)
    resolve!(alert)
    {:ok, view, _} = open(conn, admin)

    assert has_element?(view, "#proposal-#{p.id}", "alert resolved")
    view |> element("#proposal-#{p.id} button", "Reject as moot") |> render_click()

    assert %{status: :rejected, approval_reason: reason} = reload(p)
    assert reason =~ "resolved"
  end

  test "without a coding-agent service there are no add-on sections", %{conn: conn, admin: admin} do
    Application.delete_env(:ops_center, :coding_agent_url)
    {:ok, view, _} = open(conn, admin)
    refute has_element?(view, "#gate-cards")
    refute has_element?(view, "#held-prs")
    refute has_element?(view, "#addon-down")
  end

  test "gate cards are decided over core's credential, naming the human", %{
    conn: conn,
    admin: admin
  } do
    service(cards: [card()])
    {:ok, view, _} = open(conn, admin)

    assert has_element?(view, "#gate-gate-1", "fs_write")
    assert has_element?(view, "#gate-gate-1", "shop")

    view |> element("#gate-gate-1 button", "Approve") |> render_click()

    assert_received {:svc, "POST", "/api/approvals/gate-1/resolve", "Bearer core-svc-token",
                     %{"decision" => "approved", "actor_email" => email}}

    assert email == to_string(admin.email)

    view |> element("#gate-gate-1 button", "Deny") |> render_click()
    assert_received {:svc, "POST", "/api/approvals/gate-1/resolve", _, %{"decision" => "denied"}}
  end

  test "a held PR is merged by the human", %{conn: conn, admin: admin} do
    service(held: [held()])
    {:ok, view, _} = open(conn, admin)

    assert has_element?(view, "#held-shop-42", "Fix the cart total")
    view |> element("#held-shop-42 button", "Merge") |> render_click()

    assert_received {:svc, "POST", "/api/held_prs/shop/42/merge", "Bearer core-svc-token", %{"actor_email" => email}}

    assert email == to_string(admin.email)
  end

  test "an unreachable service shows a banner, and proposals still work", %{
    conn: conn,
    admin: admin
  } do
    p = propose!()
    service(down: true)
    {:ok, view, html} = open(conn, admin)

    assert html =~ "The Agents add-on is unreachable"
    assert has_element?(view, "#proposal-#{p.id}")
  end

  test "an approvals broadcast refreshes the page", %{conn: conn, admin: admin} do
    {:ok, view, _} = open(conn, admin)
    p = propose!()

    Broadcaster.broadcast(:approvals, %{project_id: nil, user_ids: [], reason: :created})
    assert has_element?(view, "#proposal-#{p.id}")
  end

  test "the sidebar links to approvals with a count", %{conn: conn, admin: admin} do
    propose!()
    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/audit")
    assert html =~ ~s(href="/approvals")
    assert html =~ ~r/id="nav-approvals-count"[^>]*>\s*1\s*</
  end

  test "Mission Control's approvals card links here", %{conn: conn, admin: admin} do
    propose!()
    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/")
    assert has_element?(view, ~s(#needs-you-approvals[href="/approvals"]))
  end
end

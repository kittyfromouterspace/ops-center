defmodule OpsCenterWeb.Api.V1.ApprovalsControllerTest do
  @moduledoc """
  B-2291: the phone's approvals surface. One endpoint over both approval
  systems — ops_center-native ActionProposals (approve/reject through the
  resource's own policy + reason + audit stamping) and the forge's ephemeral
  gate cards (proxied with the CALLER'S credential forwarded, never the
  daemon token). Admin-only throughout; the forge is stubbed via the
  `:coding_agent_http_opts` seam, so no test reaches forge.example.org.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Factory

  @forge __MODULE__.ForgeStub
  @last_auth {__MODULE__, :forge_last_auth}

  setup do
    admin = Factory.create!(:admin)
    key = ApiKey.create!(admin.id, %{label: "approvals-test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    Application.put_env(:ops_center, :coding_agent_token, "svc-token")

    on_exit(fn ->
      Application.delete_env(:ops_center, :coding_agent_http_opts)
      Application.delete_env(:ops_center, :coding_agent_token)
    end)

    %{
      admin: admin,
      conn: put_req_header(build_conn(), "authorization", "Bearer #{plaintext}"),
      admin_bearer: "Bearer #{plaintext}",
      # What the forge must see in X-OpsCenter-Key: the RAW credential — the
      # forge adds its own Bearer when resolving against /me.
      admin_credential: plaintext
    }
  end

  defp member_conn do
    user = Factory.create!(:user)
    key = ApiKey.create!(user.id, %{label: "approvals-member"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    put_req_header(build_conn(), "authorization", "Bearer #{plaintext}")
  end

  defp admin_conn do
    admin = Factory.create!(:admin)
    key = ApiKey.create!(admin.id, %{label: "approvals-notify"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    put_req_header(build_conn(), "authorization", "Bearer #{plaintext}")
  end

  # A proposal authored by a (non-admin) agent key: policy puts it straight
  # to :awaiting_approval — the exact row an operator would find waiting.
  defp propose!(opts \\ []) do
    agent = %{
      platform_role: :mission_user,
      agent_principal: true,
      id: Ash.UUID.generate(),
      email: "ops-agent@example.org"
    }

    {:ok, created} =
      ActionProposalCreate
      |> Ash.ActionInput.for_action(
        :propose,
        %{
          trigger_type: "alert",
          trigger_id: Keyword.get(opts, :trigger_id, "alert-1"),
          proposed_action: "acknowledge it",
          tool_name: Keyword.get(opts, :tool_name, "acknowledge_alert"),
          tool_args:
            Keyword.get_lazy(opts, :tool_args, fn ->
              %{"alert_id" => Factory.create!(:alert).id}
            end)
        },
        actor: agent
      )
      |> Ash.run_action()

    {:ok, proposal} =
      AgentActionProposal.get(created["proposal_id"], authorize?: false)

    proposal
  end

  # The forge, stubbed. The plug runs in the test's own process, so the
  # forwarded credential is readable straight back via Process.get/1.
  defp stub_forge(opts) do
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @forge})

    Req.Test.stub(@forge, fn
      %Plug.Conn{method: "GET", path_info: ["api", "approvals", "history"]} = conn ->
        record_auth(conn)
        Req.Test.json(conn, %{recent: Keyword.get(opts, :recent, [])})

      %Plug.Conn{method: "GET", path_info: ["api", "approvals"]} = conn ->
        record_auth(conn)
        Req.Test.json(conn, %{cards: Keyword.fetch!(opts, :cards)})

      %Plug.Conn{method: "POST", path_info: ["api", "approvals", _id, "resolve"]} = conn ->
        record_auth(conn)
        {status, body} = Keyword.fetch!(opts, :resolve)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(body))

      conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, ~s({"error":"unexpected"}))
    end)
  end

  defp record_auth(conn) do
    {:ok, raw, _conn} = Plug.Conn.read_body(conn)
    if raw != "", do: Process.put({__MODULE__, :forge_last_body}, Jason.decode!(raw))

    case Plug.Conn.get_req_header(conn, "authorization") do
      [v | _] -> Process.put(@last_auth, v)
      [] -> Process.put(@last_auth, nil)
    end
  end

  defp forge_down do
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @forge})

    Req.Test.stub(@forge, fn conn ->
      Process.sleep(200)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, ~s({"error":"slow"}))
    end)
  end

  describe "GET /api/v1/approvals" do
    test "401 without a credential" do
      assert json_response(get(build_conn(), ~p"/api/v1/approvals"), 401)
    end

    test "403 for a non-admin" do
      assert %{"error" => "approvals are admin-only"} =
               json_response(get(member_conn(), ~p"/api/v1/approvals"), 403)
    end

    test "merges awaiting proposals with live forge gate cards", %{
      conn: conn,
      admin_credential: credential
    } do
      proposal = propose!()

      stub_forge(
        cards: [%{"approval_id" => "gate-1", "tool" => "fs_write"}],
        recent: [
          %{
            "approval_id" => "gate-0",
            "session_id" => "run-9",
            "tool" => "fs_apply_patch",
            "decision" => "approved",
            "actor" => "away@example.com",
            "reason" => nil,
            "at" => "2026-10-28T08:00:00Z"
          }
        ]
      )

      proposal_id = proposal.id

      body = json_response(get(conn, ~p"/api/v1/approvals"), 200)

      assert body["gate_cards_available"] == true
      assert [%{"approval_id" => "gate-1", "tool" => "fs_write"}] = body["gate_cards"]
      assert [%{"approval_id" => "gate-0", "decision" => "approved"}] = body["recent"]

      assert [
               %{
                 "id" => ^proposal_id,
                 "status" => "awaiting_approval",
                 "tool_name" => "acknowledge_alert"
               }
             ] =
               body["proposals"]

      # Identity is FORWARDED, scheme-stripped: the forge saw the raw
      # credential, not a daemon token and not a double Bearer.
      assert Process.get(@last_auth) == "Bearer svc-token"
      refute Process.get(@last_auth) =~ credential
    end

    test "the forge being down hides the cards, never the proposals", %{conn: conn} do
      propose!()
      forge_down()

      body = json_response(get(conn, ~p"/api/v1/approvals"), 200)

      assert body["gate_cards_available"] == false
      assert body["gate_cards"] == []
      assert body["recent"] == []
      assert length(body["proposals"]) == 1
      assert [%{"incident" => nil}] = body["proposals"]
    end

    test "B-2556: an incident restart shows what its situation is rooted at", %{conn: conn} do
      forge_down()
      now = DateTime.utc_now()

      situation =
        OpsCenter.Insight.Situation.create!(
          %{
            key: "shared_symptom:app_c:#{System.unique_integer([:positive])}",
            status: :open,
            title: "third_app: nxdomain on 2 of 2 replicas",
            rule: "shared_symptom",
            rules: ["shared_symptom"],
            members: [],
            member_count: 1,
            entities: ["error:nxdomain", "project:third_app", "server:server4"],
            root_entities: ["error:nxdomain", "project:third_app"],
            projects: ["third_app"],
            blast_radius: 1,
            evidence: [],
            first_seen_at: now,
            last_seen_at: now,
            score: 41,
            band: "P2",
            scorer_version: 4
          },
          authorize?: false
        )

      propose!(
        tool_name: "restart_host_unit",
        trigger_id: "sit-#{situation.id}",
        tool_args: %{
          "server" => "server4",
          "unit" => "systemd-resolved.service",
          "reason" => "incident",
          "situation_id" => situation.id
        }
      )

      body = json_response(get(conn, ~p"/api/v1/approvals"), 200)

      assert [%{"tool_name" => "restart_host_unit", "incident" => incident}] = body["proposals"]
      assert incident["link"] == "situation"
      assert incident["scope"] == "project"
      assert incident["root_entities"] == ["error:nxdomain", "project:third_app"]
      assert incident["title"] =~ "nxdomain"
    end
  end

  describe "POST /api/v1/approvals/proposals/:id/approve" do
    test "approves with a reason and stamps the admin as approver", %{conn: conn, admin: admin} do
      proposal = propose!()

      body =
        json_response(
          post(conn, ~p"/api/v1/approvals/proposals/#{proposal.id}/approve", %{
            "approval_reason" => "verified against the alert; safe"
          }),
          200
        )

      assert body["status"] == "approved"
      assert body["approval_reason"] == "verified against the alert; safe"
      assert body["approved_by_email"] == to_string(admin.email)
    end

    test "a blank reason is 422 and the proposal stays awaiting", %{conn: conn} do
      proposal = propose!()

      assert %{"error" => "approval_reason is required"} =
               json_response(
                 post(conn, ~p"/api/v1/approvals/proposals/#{proposal.id}/approve", %{
                   "approval_reason" => "   "
                 }),
                 422
               )

      {:ok, still} = AgentActionProposal.get(proposal.id, authorize?: false)
      assert to_string(still.status) == "awaiting_approval"
    end

    test "an unknown id reads as 404", %{conn: conn} do
      assert %{"error" => _} =
               json_response(
                 post(conn, ~p"/api/v1/approvals/proposals/#{Ash.UUID.generate()}/approve", %{
                   "approval_reason" => "x"
                 }),
                 404
               )
    end

    test "members cannot approve" do
      proposal = propose!()

      assert %{"error" => "approvals are admin-only"} =
               json_response(
                 post(
                   member_conn(),
                   ~p"/api/v1/approvals/proposals/#{proposal.id}/approve",
                   %{"approval_reason" => "x"}
                 ),
                 403
               )
    end
  end

  describe "POST /api/v1/approvals/proposals/:id/reject" do
    test "rejects with a reason and stamps the admin", %{conn: conn, admin: admin} do
      proposal = propose!()

      body =
        json_response(
          post(conn, ~p"/api/v1/approvals/proposals/#{proposal.id}/reject", %{
            "approval_reason" => "the trigger already cleared"
          }),
          200
        )

      assert body["status"] == "rejected"
      assert body["approved_by_email"] == to_string(admin.email)
    end
  end

  describe "POST /api/v1/approvals/gate/:id/resolve" do
    test "proxies to the service with its own credential, not the caller's", %{
      conn: conn,
      admin_credential: credential
    } do
      stub_forge(cards: [], resolve: {200, %{}})

      body =
        json_response(
          post(conn, ~p"/api/v1/approvals/gate/gate-9/resolve", %{"decision" => "approved"}),
          200
        )

      assert body["approval_id"] == "gate-9"
      assert body["actor"]
      # B-5057: the human is named in the body, so a service that trusts
      # core's credential attributes the decision without the legacy
      # credential forwarding.
      assert Process.get({__MODULE__, :forge_last_body})["actor_email"] == body["actor"]
      assert Process.get(@last_auth) == "Bearer svc-token"
      refute Process.get(@last_auth) =~ credential
    end

    test "with no coding-agent service configured the resolve reads as 501", %{conn: conn} do
      url = Application.get_env(:ops_center, :coding_agent_url)
      Application.delete_env(:ops_center, :coding_agent_url)
      on_exit(fn -> Application.put_env(:ops_center, :coding_agent_url, url) end)

      assert %{"error" => "coding-agent service not configured"} =
               json_response(
                 post(conn, ~p"/api/v1/approvals/gate/g1/resolve", %{"decision" => "approved"}),
                 501
               )
    end

    test "a card that timed out on the forge reads as 404", %{conn: conn} do
      stub_forge(cards: [], resolve: {404, %{}})

      assert %{"error" => _} =
               json_response(
                 post(conn, ~p"/api/v1/approvals/gate/gone/resolve", %{"decision" => "denied"}),
                 404
               )
    end

    test "a bogus decision is 422 before any forge call", %{conn: conn} do
      assert %{"error" => _} =
               json_response(
                 post(conn, ~p"/api/v1/approvals/gate/x/resolve", %{"decision" => "perhaps"}),
                 422
               )
    end
  end

  describe "POST /api/v1/approvals/notify" do
    test "accepts an admin ping from the forge's daemon credential" do
      assert %{"ok" => true} =
               json_response(
                 post(
                   admin_conn(),
                   ~p"/api/v1/approvals/notify",
                   %{
                     "title" => "gate card: git_commit",
                     "body" => "coder is blocked on lf",
                     "session_id" => "run_1"
                   }
                 ),
                 200
               )
    end

    test "403 for a non-admin" do
      assert %{"error" => "approvals are admin-only"} =
               json_response(
                 post(member_conn(), ~p"/api/v1/approvals/notify", %{
                   "title" => "x",
                   "body" => "y"
                 }),
                 403
               )
    end

    test "422 without title and body", %{conn: conn} do
      assert %{"error" => _} = json_response(post(conn, ~p"/api/v1/approvals/notify", %{}), 422)
    end
  end
end

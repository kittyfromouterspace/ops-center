defmodule OpsCenterWeb.Api.V1.WatchControllerTest do
  @moduledoc """
  B-3014/B-3015: watch-scoped credentials, the redacted watch projections, and
  the server-side `watch_action` policy.

  The forge is stubbed through the same `:coding_agent_http_opts` seam as the
  phone approvals tests, so nothing reaches forge.example.org.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.WatchDevice
  alias OpsCenter.Factory

  @forge __MODULE__.ForgeStub

  setup do
    admin = Factory.create!(:admin)
    key = ApiKey.create!(admin.id, %{label: "watch-test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    Application.put_env(:ops_center, :coding_agent_token, "svc-token")

    on_exit(fn ->
      Application.delete_env(:ops_center, :coding_agent_http_opts)
      Application.delete_env(:ops_center, :coding_agent_token)
    end)

    %{
      admin: admin,
      admin_conn: put_req_header(build_conn(), "authorization", "Bearer #{plaintext}"),
      admin_bearer: "Bearer #{plaintext}"
    }
  end

  defp member_conn do
    user = Factory.create!(:user)
    key = ApiKey.create!(user.id, %{label: "watch-member"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    put_req_header(build_conn(), "authorization", "Bearer #{plaintext}")
  end

  defp watch_conn(admin, label \\ "Garmin fenix 8 Pro") do
    {:ok, device} =
      WatchDevice.register(
        admin.id,
        label,
        DateTime.shift(DateTime.utc_now(), day: 30),
        actor: admin
      )

    token = Ash.Resource.get_metadata(device, :plaintext_token)

    {put_req_header(build_conn(), "authorization", "Bearer #{token}"), device, token}
  end

  defp propose! do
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
          trigger_id: "alert-1",
          proposed_action: "acknowledge it",
          tool_name: "acknowledge_alert",
          tool_args: %{"alert_id" => Factory.create!(:alert).id}
        },
        actor: agent
      )
      |> Ash.run_action()

    {:ok, proposal} = AgentActionProposal.get(created["proposal_id"], authorize?: false)
    proposal
  end

  defp stub_forge(opts) do
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @forge})

    Req.Test.stub(@forge, fn
      %Plug.Conn{method: "GET", path_info: ["api", "approvals", "history"]} = conn ->
        Req.Test.json(conn, %{recent: []})

      %Plug.Conn{method: "GET", path_info: ["api", "approvals"]} = conn ->
        Req.Test.json(conn, %{cards: Keyword.get(opts, :cards, [])})

      %Plug.Conn{method: "GET", path_info: ["api", "pulse"]} = conn ->
        Req.Test.json(conn, Keyword.fetch!(opts, :pulse))

      %Plug.Conn{method: "POST", path_info: ["api", "approvals", _id, "resolve"]} = conn ->
        {status, body} = Keyword.get(opts, :resolve, {200, %{ok: true}})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(body))

      conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, ~s({"error":"unexpected"}))
    end)
  end

  defp pulse_payload do
    %{
      "ready" => true,
      "queue" => %{"available" => 1, "executing" => 2},
      "paused" => false,
      "sre_mode" => "shadow",
      "running" => [
        %{
          "run_id" => "r1",
          "goal" => "ship B-3014",
          "project_slug" => "ops_center",
          "agent_name" => "coder-3",
          "branch" => "main",
          "started_at" => "2026-11-23T10:00:00Z"
        }
      ],
      "today" => %{
        "runs" => %{"succeeded" => 3, "failed" => 1, "running" => 1},
        "usage" => %{"calls" => 31, "cost_usd" => 4.12},
        "by_model" => [],
        "quota" => []
      },
      "availability" => [],
      "feed" => []
    }
  end

  defp gate_card(tool) do
    %{
      "approval_id" => "gate-#{tool}",
      "session_id" => "run-1",
      "tool" => tool,
      "preview" => %{"command" => "rm -rf /srv/secret"},
      "requested_at" => "2026-11-23T10:00:00Z",
      # Relative to now: a fixed timestamp expires and the gate test goes red
      # the afternoon it was written.
      "expires_at" => DateTime.utc_now() |> DateTime.shift(hour: 4) |> DateTime.to_iso8601(),
      "run" => %{
        "project_slug" => "example_app",
        "agent_name" => "coder-3",
        "branch" => "main",
        "goal" => "ship B-3014"
      }
    }
  end

  describe "credential isolation" do
    test "a watch token cannot read the general API", %{admin: admin} do
      {watch, _device, _token} = watch_conn(admin)
      assert response(get(watch, ~p"/api/v1/me"), 401)
    end

    test "an admin API key cannot read the watch API", %{admin_conn: conn} do
      assert json_response(get(conn, ~p"/api/v1/watch/snapshot"), 401)
    end

    test "an unauthenticated watch request is 401" do
      assert json_response(get(build_conn(), ~p"/api/v1/watch/approvals"), 401)
    end
  end

  describe "pairing" do
    test "start -> approve -> list -> revoke", %{admin_conn: conn} do
      started =
        conn
        |> post(~p"/api/v1/watch/pair/start")
        |> json_response(200)

      assert started["code"] =~ ~r/^[0-9A-Z]{4}-[0-9A-Z]{4}$/
      assert String.starts_with?(started["poll_token"], "ocp_")
      assert started["qr_payload"] =~ "opscentermobile://watch/pair?code="

      device =
        conn
        |> post(~p"/api/v1/watch-devices/pair", %{
          "code" => started["code"],
          "label" => "Garmin fenix 8 Pro"
        })
        |> json_response(200)

      assert device["label"] == "Garmin fenix 8 Pro"
      assert device["status"] == "active"
      refute Map.has_key?(device, "token")

      listed = conn |> get(~p"/api/v1/watch-devices") |> json_response(200)
      assert [%{"id" => id}] = listed["data"]
      assert id == device["id"]

      assert response(delete(conn, ~p"/api/v1/watch-devices/#{id}"), 204)

      revoked = conn |> get(~p"/api/v1/watch-devices") |> json_response(200)
      assert [%{"status" => "revoked"}] = revoked["data"]
    end

    test "pair approval is admin-only" do
      started =
        build_conn()
        |> post(~p"/api/v1/watch/pair/start")
        |> json_response(200)

      assert %{"error" => "pairing a watch is admin-only"} =
               member_conn()
               |> post(~p"/api/v1/watch-devices/pair", %{"code" => started["code"]})
               |> json_response(403)
    end

    test "an unknown code reads 404", %{admin_conn: conn} do
      assert %{"error" => "pairing code is invalid, expired, or already used"} =
               conn
               |> post(~p"/api/v1/watch-devices/pair", %{"code" => "ZZZZ-ZZZZ"})
               |> json_response(404)
    end
  end

  describe "snapshot" do
    test "returns a compact verdict and counts", %{admin: admin} do
      stub_forge(pulse: pulse_payload())
      {watch, _device, _token} = watch_conn(admin)

      body = watch |> get(~p"/api/v1/watch/snapshot") |> json_response(200)

      assert body["verdict"]["label"] in ["ALL QUIET", "DRIFT", "PAGES FIRING"]
      assert body["counts"]["gate_cards"] == 0
      assert body["pulse"]["agents_running"] == 1
      assert body["pulse"]["queue"] == 3
      assert body["generated_at"]
      refute Map.has_key?(body, "forge")
    end

    test "the forge being down degrades the verdict", %{admin: admin} do
      Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @forge})
      Req.Test.stub(@forge, fn conn -> Plug.Conn.send_resp(conn, 500, "down") end)

      {watch, _device, _token} = watch_conn(admin)

      body = watch |> get(~p"/api/v1/watch/snapshot") |> json_response(200)
      assert body["verdict"]["label"] == "FORGE UNREACHABLE"
      assert body["pulse"]["available"] == false
    end
  end

  describe "approvals" do
    test "gate previews are never sent to the watch", %{admin: admin} do
      stub_forge(cards: [gate_card("fs_write")])
      {watch, _device, _token} = watch_conn(admin)

      body = watch |> get(~p"/api/v1/watch/approvals") |> json_response(200)

      assert [gate] = body["gate_cards"]
      assert gate["title"] == "fs_write"
      assert gate["project"] == "example_app"
      assert gate["watch_action"] == "allow"
      assert gate["expires_in_seconds"] > 0
      refute Map.has_key?(gate, "preview")

      raw = Jason.encode!(body)
      refute raw =~ "rm -rf"
    end

    test "merge/PR gates are phone_only and cannot be decided from the watch", %{admin: admin} do
      stub_forge(cards: [gate_card("merge_pr")])
      {watch, _device, _token} = watch_conn(admin)

      detail = watch |> get(~p"/api/v1/watch/approvals/gate-merge_pr") |> json_response(200)
      assert detail["watch_action"] == "phone_only"
      assert detail["preview_redacted"] == true

      assert %{"error" => "this gate must be decided on the phone"} =
               watch
               |> post(~p"/api/v1/watch/approvals/gate-merge_pr/decision", %{
                 "decision" => "approve",
                 "kind" => "gate"
               })
               |> json_response(403)
    end

    test "an allowed gate decision is forwarded to the forge", %{admin: admin} do
      stub_forge(cards: [gate_card("fs_write")])
      {watch, _device, _token} = watch_conn(admin)

      body =
        watch
        |> post(~p"/api/v1/watch/approvals/gate-fs_write/decision", %{
          "decision" => "approve",
          "kind" => "gate"
        })
        |> json_response(200)

      assert body["status"] == "approved"
      assert body["via"] == "garmin-watch"
    end

    test "a proposal is approved once, with device attribution", %{admin: admin} do
      stub_forge(cards: [])
      {watch, device, _token} = watch_conn(admin, "Operator watch")
      proposal = propose!()

      first =
        watch
        |> post(~p"/api/v1/watch/approvals/#{proposal.id}/decision", %{
          "decision" => "approve",
          "kind" => "proposal",
          "reason_key" => "reviewed"
        })
        |> json_response(200)

      assert first["status"] == "approved"

      {:ok, updated} = AgentActionProposal.get(proposal.id, authorize?: false)
      assert updated.status == :approved
      assert updated.approval_reason =~ "approved via Garmin watch (Operator watch)"
      assert to_string(updated.approved_by_email) == to_string(admin.email)

      second =
        watch
        |> post(~p"/api/v1/watch/approvals/#{proposal.id}/decision", %{
          "decision" => "approve",
          "kind" => "proposal",
          "reason_key" => "reviewed"
        })
        |> json_response(200)

      assert second["status"] == "already_decided"
      assert second["already"] == true
      assert device.id
    end

    test "a rejection requires a preset reason", %{admin: admin} do
      stub_forge(cards: [])
      {watch, _device, _token} = watch_conn(admin)
      proposal = propose!()

      assert %{"error" => "a preset rejection reason is required"} =
               watch
               |> post(~p"/api/v1/watch/approvals/#{proposal.id}/decision", %{
                 "decision" => "reject",
                 "kind" => "proposal"
               })
               |> json_response(422)
    end
  end
end

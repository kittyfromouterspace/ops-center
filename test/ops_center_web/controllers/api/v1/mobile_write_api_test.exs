defmodule OpsCenterWeb.Api.V1.MobileWriteApiTest do
  @moduledoc """
  Mobile write API (B-159): auth gating + wire-shape contract for the alert
  triage verbs (`acknowledge` / `extend-ack` / `clear-ack` / `resolve`) and the
  deploy pause lever (`intent/pause` / `intent/resume`), in the style of
  `MobileReadApiTest` (B-158).
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory

  defp api_key!(user) do
    key = ApiKey.create!(user.id, %{label: "test"}, authorize?: false)
    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  defp with_key(conn, user), do: put_req_header(conn, "authorization", "Bearer #{api_key!(user)}")

  defp post_json(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  defp alert!(attrs \\ %{}) do
    Alert.upsert_for_service!(
      Map.merge(
        %{
          service_name: "api",
          alert_type: :service_down,
          severity: :critical,
          status: :active,
          message: "three probes failed",
          notified_at: nil,
          metadata: %{}
        },
        Map.new(attrs)
      ),
      authorize?: false
    )
  end

  defp intent_for!(project) do
    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: project.id}, authorize?: false)
    |> Ash.create!()
  end

  defp iso(minutes_from_now) do
    DateTime.utc_now()
    |> DateTime.shift(minute: minutes_from_now)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  describe "POST /api/v1/alerts/:id/acknowledge" do
    test "401 without a bearer token", %{conn: conn} do
      alert = alert!()

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/v1/alerts/#{alert.id}/acknowledge", Jason.encode!(%{}))

      assert %{"error" => _} = json_response(conn, 401)
    end

    test "200 with an admin key, under the reason threshold no reason is needed", %{conn: conn} do
      admin = create_admin()
      alert = alert!()

      conn =
        post_json(with_key(conn, admin), ~p"/api/v1/alerts/#{alert.id}/acknowledge", %{
          "acknowledged_until" => iso(10)
        })

      assert %{"status" => "acknowledged", "ack_reason" => nil, "acknowledged_until" => until} =
               json_response(conn, 200)

      assert {:ok, until, 0} = DateTime.from_iso8601(until)
      assert DateTime.after?(until, DateTime.utc_now())

      reloaded = Ash.get!(Alert, alert.id, authorize?: false)
      assert reloaded.acknowledged_at
    end

    test "422 when the window is past the reason threshold and no reason arrives", %{conn: conn} do
      admin = create_admin()
      alert = alert!()

      # two days out — well past reason_required_after_minutes/0 (30) with no
      # ack_reason: the AckWindow validation must reject it
      conn =
        post_json(with_key(conn, admin), ~p"/api/v1/alerts/#{alert.id}/acknowledge", %{
          "acknowledged_until" => iso(2 * 24 * 60)
        })

      assert %{"error" => "validation failed"} = json_response(conn, 422)

      reloaded = Ash.get!(Alert, alert.id, authorize?: false)
      assert reloaded.status == :active
    end

    test "403/404 for a member key (B-4846: it may not even see the alert)", %{conn: conn} do
      member = create_user()
      alert = alert!()

      conn =
        post_json(with_key(conn, member), ~p"/api/v1/alerts/#{alert.id}/acknowledge", %{
          "acknowledged_until" => iso(10)
        })

      assert conn.status in [403, 404]

      reloaded = Ash.get!(Alert, alert.id, authorize?: false)
      assert reloaded.status == :active
    end

    test "404 for an alert that does not exist", %{conn: conn} do
      admin = create_admin()

      conn =
        post_json(
          with_key(conn, admin),
          ~p"/api/v1/alerts/#{Ecto.UUID.generate()}/acknowledge",
          %{
            "acknowledged_until" => iso(10)
          }
        )

      assert %{"error" => "alert not found"} = json_response(conn, 404)
    end
  end

  describe "POST /api/v1/alerts/:id/extend-ack" do
    test "200 on an acknowledged alert, a fresh reason overwrites", %{conn: conn} do
      admin = create_admin()
      alert = alert!()

      conn =
        post_json(with_key(conn, admin), ~p"/api/v1/alerts/#{alert.id}/acknowledge", %{
          "acknowledged_until" => iso(10)
        })

      assert %{"status" => "acknowledged"} = json_response(conn, 200)

      conn =
        post_json(with_key(build_conn(), admin), ~p"/api/v1/alerts/#{alert.id}/extend-ack", %{
          "acknowledged_until" => iso(3 * 24 * 60),
          "ack_reason" => "on leave until Thursday, OPS-1"
        })

      assert %{"status" => "acknowledged", "ack_reason" => reason} = json_response(conn, 200)
      assert reason =~ "OPS-1"
    end

    test "200 keeps the recorded reason when the extension comes with none", %{conn: conn} do
      admin = create_admin()
      alert = alert!()

      conn =
        post_json(with_key(conn, admin), ~p"/api/v1/alerts/#{alert.id}/acknowledge", %{
          "acknowledged_until" => iso(10),
          "ack_reason" => "first triage, OPS-2"
        })

      assert %{"status" => "acknowledged"} = json_response(conn, 200)

      conn =
        post_json(with_key(build_conn(), admin), ~p"/api/v1/alerts/#{alert.id}/extend-ack", %{
          "acknowledged_until" => iso(2 * 24 * 60)
        })

      assert %{"ack_reason" => "first triage, OPS-2"} = json_response(conn, 200)
    end
  end

  describe "POST /api/v1/alerts/:id/clear-ack" do
    test "200 drops the acknowledgement and reactivates", %{conn: conn} do
      admin = create_admin()
      alert = alert!()

      conn =
        post_json(with_key(conn, admin), ~p"/api/v1/alerts/#{alert.id}/acknowledge", %{
          "acknowledged_until" => iso(10)
        })

      assert %{"status" => "acknowledged"} = json_response(conn, 200)

      conn =
        post_json(with_key(build_conn(), admin), ~p"/api/v1/alerts/#{alert.id}/clear-ack", %{})

      assert %{
               "status" => "active",
               "acknowledged_at" => nil,
               "acknowledged_until" => nil,
               "ack_reason" => nil
             } = json_response(conn, 200)
    end
  end

  describe "POST /api/v1/alerts/:id/resolve" do
    test "200 resolves the alert", %{conn: conn} do
      admin = create_admin()
      alert = alert!()

      conn = post_json(with_key(conn, admin), ~p"/api/v1/alerts/#{alert.id}/resolve", %{})

      assert %{"status" => "resolved"} = json_response(conn, 200)

      reloaded = Ash.get!(Alert, alert.id, authorize?: false)
      assert reloaded.status == :resolved
    end
  end

  describe "POST /api/v1/projects/:id/intent/{pause,resume}" do
    test "401 without a bearer token", %{conn: conn} do
      project = Factory.create!(:project)

      conn = post(conn, ~p"/api/v1/projects/#{project.id}/intent/pause")

      assert %{"error" => _} = json_response(conn, 401)
    end

    test "200 pause then resume flips the lever", %{conn: conn} do
      admin = create_admin()
      project = Factory.create!(:project)
      intent = intent_for!(project)

      conn = post(with_key(conn, admin), ~p"/api/v1/projects/#{project.id}/intent/pause")

      assert %{"status" => "ok", "message" => message} = json_response(conn, 200)
      assert message =~ "paused"

      assert Ash.get!(ProjectIntent, intent.id, authorize?: false).paused

      conn = post(with_key(build_conn(), admin), ~p"/api/v1/projects/#{project.id}/intent/resume")

      assert %{"status" => "ok", "message" => message} = json_response(conn, 200)
      assert message =~ "resumed"

      refute Ash.get!(ProjectIntent, intent.id, authorize?: false).paused
    end

    test "404 when the project has no intent row", %{conn: conn} do
      admin = create_admin()
      project = Factory.create!(:project)

      conn = post(with_key(conn, admin), ~p"/api/v1/projects/#{project.id}/intent/pause")

      assert %{"error" => "no intent for this project"} = json_response(conn, 404)
    end

    test "403/404 for a member key (B-4846: it may not even see the alert)", %{conn: conn} do
      member = create_user()
      project = Factory.create!(:project)
      _intent = intent_for!(project)

      # B-4846/B-4847: a :user reads only member projects' intents.
      OpsCenter.Domain.ProjectMembership.add_member!(
        %{project_id: project.id, user_id: member.id, role: :member},
        authorize?: false
      )

      conn = post(with_key(conn, member), ~p"/api/v1/projects/#{project.id}/intent/pause")

      assert %{"error" => "not authorized"} = json_response(conn, 403)
    end
  end
end

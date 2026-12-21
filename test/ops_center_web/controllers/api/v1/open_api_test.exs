defmodule OpsCenterWeb.Api.V1.OpenApiTest do
  @moduledoc """
  The published OpenAPI spec must describe the composite operator endpoints
  (`/api/v1/drift`, `/api/v1/mission-control`, `/api/v1/me`) as accurately as
  it describes the JSON:API resources.

  B-158 handed the mobile client a spec and told it to generate its types
  from it — but the composite endpoints were plain Phoenix controllers, so
  AshJsonApi's generator could not see them. The client was left hand-writing
  `lib/types.ts` against a server it could not read, and the two drifted: the
  client's `Decision` union listed 10 of the server's 32 values and carried two
  the server had never emitted.

  `OpsCenterWeb.Api.V1.OpenApi` closes that gap. This module is the guarantee
  that the spec stays true:

    * the composite endpoints must be *in* the spec at all;
    * every key the serializer emits must be declared in the schema, and every
      key the schema declares must be emitted — at every level of nesting, so
      a field added to `Serializer` without a schema update fails the suite
      instead of silently reaching the client;
    * every enumerated value the server can emit must be inside the published
      enum.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenterWeb.Api.V1.OpenApi

  setup do
    admin = Factory.create!(:admin)
    key = ApiKey.create!(admin.id, %{label: "openapi-test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    %{
      admin: admin,
      conn: put_req_header(build_conn(), "authorization", "Bearer #{plaintext}")
    }
  end

  # The OpenAPI controller writes the spec with a bare `send_resp/3`, so it
  # carries no content-type — decode the body directly rather than going
  # through `json_response/2`. The path is a `forward`, not a `get`, so it has
  # ── The composite endpoints must be in the spec ───────────────────────────

  # no verified route to check against.
  defp spec(conn) do
    body = conn |> get("/api/v1/open_api") |> response(200)
    Jason.decode!(body)
  end

  defp schemas(spec), do: spec["components"]["schemas"]

  describe "GET /api/v1/open_api" do
    test "describes the composite endpoints alongside the JSON:API resources", %{conn: conn} do
      paths = spec(conn)["paths"]

      assert Map.has_key?(paths, "/api/v1/drift")
      assert Map.has_key?(paths, "/api/v1/mission-control")
      assert Map.has_key?(paths, "/api/v1/me")
      assert Map.has_key?(paths, "/api/v1/push-devices")
      assert Map.has_key?(paths, "/api/v1/approvals")

      # The resourceful reads are still there — the composite endpoints are
      # additive, not a replacement.
      assert Map.has_key?(paths, "/api/v1/alerts")
      assert Map.has_key?(paths, "/api/v1/incidents")
    end

    test "declares the composite schemas", %{conn: conn} do
      s = schemas(spec(conn))

      for name <- [
            "drift-row-list",
            "drift-row",
            "mission-control",
            "mc-row",
            "project",
            "project-intent",
            "replica-state",
            "build-artifact",
            "alert-summary",
            "reconciler-decision",
            "project-summary",
            "now-band",
            "soon-band",
            "build-queue-item",
            "deployment",
            "capacity-pressure",
            "group-rollup",
            "me",
            "me-project",
            "push-device-list",
            "push-device",
            "push-device-register",
            "approvals-surface",
            "proposal-summary",
            "gate-card",
            "approval-reason-request",
            "gate-decision-request",
            "gate-decision-result"
          ] do
        assert Map.has_key?(s, name), "expected the spec to declare #{name}"
      end
    end

    test "the operations are documented with a 200 and a 401", %{conn: conn} do
      paths = spec(conn)["paths"]

      for path <- [
            "/api/v1/drift",
            "/api/v1/mission-control",
            "/api/v1/me",
            "/api/v1/push-devices",
            "/api/v1/approvals"
          ] do
        responses = paths[path]["get"]["responses"]
        assert Map.has_key?(responses, "200")
        assert Map.has_key?(responses, "401")
      end
    end
  end

  describe "the spec describes the wire shape" do
    test "GET /api/v1/drift", %{conn: conn} do
      payload = conn |> get(~p"/api/v1/drift") |> json_response(200)
      s = schemas(spec(conn))

      assert_matches!(payload, s["drift-row-list"], s, "drift")
    end

    test "GET /api/v1/mission-control", %{conn: conn} do
      payload = conn |> get(~p"/api/v1/mission-control") |> json_response(200)
      s = schemas(spec(conn))

      assert_matches!(payload, s["mission-control"], s, "mission-control")
    end

    test "GET /api/v1/mission-control with an update on its way (B-5112)", %{conn: conn} do
      server = Factory.create!(:server, %{name: "openapi-pending-srv"})
      project = Factory.create!(:project, %{slug: "openapi-pending"})

      OpsCenter.Domain.ProjectIntent
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: project.id, replica_servers: [server.name], desired_version: "old-v"},
        authorize?: false
      )
      |> Ash.create!()

      ReplicaState
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: project.id, server_id: server.id, observed_version: "old-v", health: :ok},
        authorize?: false
      )
      |> Ash.create!()

      %{version: "v9.9.3", tags: %{}}
      |> ReleaseCandidate.discover!(authorize?: false)
      |> ReleaseCandidate.record!(
        %{state: :awaiting_approval, artifacts: %{project.slug => "new-v"}},
        authorize?: false
      )

      payload = conn |> get(~p"/api/v1/mission-control") |> json_response(200)
      s = schemas(spec(conn))

      assert_matches!(payload, s["mission-control"], s, "mission-control")

      summary = Enum.find(payload["project_summaries"], &(&1["project"]["slug"] == project.slug))
      assert summary["pill"] == "updating"

      assert %{
               "kind" => "release",
               "label" => "release v9.9.3 awaiting approval",
               "version" => "v9.9.3",
               "step" => "awaiting_approval",
               "waiting_for" => nil,
               "hold" => nil
             } = summary["pending"]
    end

    test "GET /api/v1/me", %{conn: conn} do
      payload = conn |> get(~p"/api/v1/me") |> json_response(200)
      s = schemas(spec(conn))

      assert_matches!(payload, s["me"], s, "me")
    end

    test "GET /api/v1/push-devices", %{conn: conn} do
      conn
      |> post(~p"/api/v1/push-devices", %{
        "expo_push_token" => "ExponentPushToken[openapi-contract-test]",
        "platform" => "android",
        "label" => "contract phone"
      })
      |> json_response(200)

      payload = conn |> get(~p"/api/v1/push-devices") |> json_response(200)
      s = schemas(spec(conn))

      assert_matches!(payload, s["push-device-list"], s, "push-devices")
    end

    # ── The schemas must describe what the serializer actually emits ─────────
    # One awaiting proposal; the forge is left unreachable (the test env
    # pins a dead URL) — the surface must still describe the shape with
    # gate cards absent.
    test "GET /api/v1/approvals", %{conn: conn} do
      agent = %{
        platform_role: :mission_user,
        agent_principal: true,
        id: Ash.UUID.generate(),
        email: "ops-agent@example.org"
      }

      {:ok, _} =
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

      payload = conn |> get(~p"/api/v1/approvals") |> json_response(200)
      s = schemas(spec(conn))

      assert_matches!(payload, s["approvals-surface"], s, "approvals")
    end
  end

  describe "the published enums" do
    test "cover every value the endpoints emit", %{conn: conn} do
      drift = conn |> get(~p"/api/v1/drift") |> json_response(200)
      mission_control = conn |> get(~p"/api/v1/mission-control") |> json_response(200)

      for row <- drift["data"] do
        assert row["health"] in OpenApi.drift_health_values()
        assert row["artifact_status"] in [nil | OpenApi.artifact_status_values()]
        assert row["decision"] in [nil | OpenApi.decision_values()]
        assert row["swap_phase"] in [nil | OpenApi.swap_phase_values()]
      end

      for row <- mission_control["rows"] do
        assert row["state"] in OpenApi.mc_state_values()
        assert row["decision"]["decision"] in [nil | OpenApi.decision_values()]
      end

      for summary <- mission_control["project_summaries"] do
        assert summary["pill"] in OpenApi.pill_values()
        assert Enum.all?(summary["states"], &(&1 in OpenApi.mc_state_values()))
      end

      assert mission_control["now"]["alert_tone"] in ["error", "warning", "info", "success"]

      for alert <- mission_control["active_alerts"] do
        assert alert["severity"] in OpenApi.alert_severity_values()
        assert alert["status"] in OpenApi.alert_status_values()
      end
    end

    test "are read from the domain, so they cannot fall behind it" do
      # ── The enums must cover what the server emits ───────────────────────────

      # These come straight from the Ash resource constraints — a domain
      # change moves the published spec with no change to the schema module.
      assert OpenApi.decision_values() ==
               decision_constraint(OpsCenter.Domain.ReconcilerDecision, :decision)

      assert OpenApi.push_platform_values() ==
               decision_constraint(OpsCenter.Domain.PushDevice, :platform)

      assert OpenApi.risk_level_values() ==
               decision_constraint(OpsCenter.Domain.AgentActionProposal, :risk_level)

      assert OpenApi.replica_health_values() ==
               decision_constraint(ReplicaState, :health)

      assert OpenApi.artifact_status_values() ==
               decision_constraint(OpsCenter.Domain.BuildArtifact, :status)

      assert OpenApi.swap_phase_values() ==
               decision_constraint(OpsCenter.Domain.SwapAttempt, :phase)

      assert OpenApi.alert_severity_values() ==
               decision_constraint(Alert, :severity)

      assert OpenApi.alert_status_values() == decision_constraint(Alert, :status)
    end

    test "cover the values the drift context derives when no replica exists" do
      # `:n_a` (paused intent — no replica is expected) and `:missing`
      # (unpaused intent with no replica — real drift). See
      # `OpsCenter.Drift.rows/1`.
      assert OpenApi.drift_health_values() ==
               OpenApi.replica_health_values() ++ ["n_a", "missing"]
    end

    test "cover the states the mission-control context derives" do
      # Pinned to `OpsCenter.MissionControl`'s per-replica state derivation.
      # If that derivation gains or drops a branch, this fails and the
      # published enum is updated with it.
      assert OpenApi.mc_state_values() ==
               ["converged", "drift", "down", "missing", "paused", "degraded", "unknown"]
    end

    test "cover the pills the mission-control context derives" do
      # Pinned to `OpsCenter.MissionControl`'s per-project pill derivation.
      assert OpenApi.pill_values() ==
               ["down", "drift", "warn", "updating", "paused", "no_intent", "no_replicas", "ok"]
    end

    test "the alert tone helper only returns published tones" do
      for alerts <- [[], [%{severity: :critical}], [%{severity: :warning}], [%{severity: :info}]] do
        tone = OpsCenter.MissionControl.alert_tone(alerts)
        assert tone in ["error", "warning", "info", "success"]
      end
    end
  end

  defp decision_constraint(resource, attribute) do
    resource
    |> Ash.Resource.Info.attribute(attribute)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
    |> Enum.map(&to_string/1)
  end

  defp assert_matches!(payload, schema, schemas, path) do
    case check(payload, schema, schemas, path) do
      [] -> :ok
      problems -> flunk("schema does not describe the payload:\n" <> Enum.join(problems, "\n"))
    end
  end

  defp check(payload, %{"$ref" => ref}, schemas, path) do
    name = ref |> String.split("/") |> List.last()
    check(payload, schemas[name], schemas, path)
  end

  # B-5112: `allOf` (how a nullable `$ref` is spelled, `ref_nil/1`) must hold
  # for every branch. Before this clause the walker read such a schema as an
  # object with no properties, so a summary with an intent failed and nested
  # nullable shapes were never checked.
  defp check(payload, %{"allOf" => branches}, schemas, path) when is_map(payload) do
    Enum.flat_map(branches, &check(payload, &1, schemas, path))
  end

  defp check(payload, schema, schemas, path) when is_map(schema) and is_map(payload) do
    if schema["oneOf"] || schema["anyOf"] do
      branches = schema["oneOf"] || schema["anyOf"]

      if Enum.any?(branches, &(check(payload, &1, schemas, path) == [])) do
        []
      else
        ["#{path}: no oneOf branch matched #{inspect(payload)}"]
      end
    else
      props = schema["properties"] || %{}
      payload_keys = payload |> Map.keys() |> MapSet.new()
      schema_keys = props |> Map.keys() |> MapSet.new()

      undeclared = MapSet.difference(payload_keys, schema_keys)
      absent = MapSet.difference(schema_keys, payload_keys)

      # ── The payload↔schema walker ────────────────────────────────────────────
      #
      # A deliberately small JSON-Schema checker, scoped to what these schemas
      # use: objects with declared properties, arrays with `items`, and `oneOf`
      # alternatives. It asserts the two directions that matter:
      #
      #   * a key the payload carries must be declared in the schema (the drift
      #     that actually happened);
      #   * a key the schema declares must be present in the payload (a schema
      #     promising a field the server never sends).
      problems =
        Enum.map(
          MapSet.to_list(undeclared),
          &"#{path}: payload key #{inspect(&1)} is not in the schema"
        ) ++
          Enum.map(
            MapSet.to_list(absent),
            &"#{path}: schema key #{inspect(&1)} is not in the payload"
          )

      nested =
        Enum.flat_map(Map.keys(payload), fn key ->
          case {Map.get(payload, key), Map.get(props, key)} do
            {nil, _} -> []
            {_value, nil} -> []
            {value, sub} -> check(value, sub, schemas, "#{path}.#{key}")
          end
        end)

      problems ++ nested
    end
  end

  defp check(payload, schema, schemas, path) when is_list(payload) and is_map(schema) do
    items = schema["items"]

    if is_nil(items) do
      []
    else
      payload
      |> Enum.with_index()
      |> Enum.flat_map(fn {value, index} -> check(value, items, schemas, "#{path}[#{index}]") end)
    end
  end

  defp check(_payload, _schema, _schemas, _path), do: []
end

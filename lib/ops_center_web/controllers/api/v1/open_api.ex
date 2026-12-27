defmodule OpsCenterWeb.Api.V1.OpenApi do
  @moduledoc """
  Extends the AshJsonApi-generated OpenAPI spec with the **composite** operator
  endpoints so the whole `/api/v1` surface is machine-readable in one document.

  ## Why this module exists

  `/api/v1/drift`, `/api/v1/mission-control` and `/api/v1/me` are plain
  Phoenix controllers, not AshJsonApi resources — a DriftRow is a *computed
  projection* with no real identity (B-158 "transport-by-shape"), so forcing
  it into JSON:API's `id`/`type`/`attributes` envelope buys nothing. The cost
  of that decision was that AshJsonApi's generator could not see them: the
  published spec covered `Alert` and `Incident` and nothing else.

  That left the mobile client hand-maintaining `lib/types.ts` against a
  server it could not read, and the two drifted (the client's `Decision` union
  listed 10 of the server's 32 values, and carried two the server had never
  emitted). B-158's stated goal was "generate TS types from
  `/api/v1/open_api`" — that only becomes true once the composite endpoints
  are *in* the spec.

  This module adds them, via AshJsonApi's `modify_open_api` hook. The spec at
  `/api/v1/open_api` then describes every read endpoint the mobile client
  consumes, and the client generates its types from that document instead of
  hand-writing them.

  ## Enum values come from the domain, not from this file

  Every enum here is read from the Ash resource's own `one_of` constraint at
  runtime (`ReplicaState.health`, `ReconcilerDecision.decision`,
  `BuildArtifact.status`, `SwapAttempt.phase`, `Alert.severity`,
  `Alert.status`). Adding a decision to the domain therefore updates the
  published spec with no change here — the schema cannot fall behind the
  values the server actually emits.

  The three enums that are *not* resource attributes (the drift `health`
  union, the mission-control `state` union, `pill` and `alert_tone`) are
  derived by the server contexts rather than stored on a row, so they are
  spelled out below. `test/ops_center_web/controllers/api/v1/open_api_test.exs`
  pins them against the contexts that produce them.

  ## The composite payloads are described, not derived

  The schemas below describe the wire shape that
  `OpsCenterWeb.Api.V1.Serializer` produces. They are a *description* of that
  shape, so they can in principle fall behind it — which is why the same test
  module asserts, for every composite endpoint, that each key the serializer
  emits is declared in the schema and vice versa. A field added to the
  serializer without a schema update fails the suite; it does not silently
  reach the client.
  """

  alias OpenApiSpex.MediaType
  alias OpenApiSpex.Operation
  alias OpenApiSpex.Parameter

  # ── Paths ─────────────────────────────────────────────────────────────────
  alias OpenApiSpex.PathItem
  alias OpenApiSpex.Reference
  alias OpenApiSpex.RequestBody
  alias OpenApiSpex.Response
  alias OpenApiSpex.Schema
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Domain.PushDevice
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.SwapAttempt

  @doc """
  The `modify_open_api` hook. Merges the composite paths and schemas into the
  AshJsonApi-generated spec.

  Wired from `OpsCenterWeb.Api.V1.JsonApiRouter`.
  """
  @spec modify(struct(), map(), keyword()) :: struct()
  def modify(spec, _conn, _opts) do
    spec
    |> Map.put(:paths, Map.merge(spec.paths, composite_paths()))
    |> update_components(&Map.merge(&1.schemas || %{}, composite_schemas()))
  end

  defp update_components(spec, fun) do
    components = spec.components || %OpenApiSpex.Components{}
    spec = Map.put(spec, :components, Map.put(components, :schemas, fun.(components)))
    spec
  end

  @doc """
  The composite endpoints, as OpenAPI path items.

  The paths are absolute (`/api/v1/...`) to match the paths AshJsonApi emits
  for the JSON:API resources — the spec's `servers` entry carries the host.
  """
  @spec composite_paths() :: %{String.t() => PathItem.t()}
  def composite_paths do
    %{
      "/api/v1/drift" => %PathItem{get: operation("drift", "drift-row-list", "Drift rows")},
      "/api/v1/mission-control" => %PathItem{
        get: operation("missionControl", "mission-control", "Mission Control dashboard")
      },
      "/api/v1/me" => %PathItem{get: operation("me", "me", "The authenticated caller")},
      # B-159 mobile write verbs — plain-JSON action endpoints over the
      # existing Alert/ProjectIntent actions. Policies decide authorization
      # exactly as on the web: 403 for a non-admin write, 404 for an absent
      # (or invisible) row, 422 for a domain validation failure.
      "/api/v1/alerts/{id}/acknowledge" => %PathItem{
        post:
          action_operation(
            "acknowledgeAlert",
            "alert-action",
            "alert-action-result",
            "Acknowledge (mute) an alert"
          )
      },
      "/api/v1/alerts/{id}/extend-ack" => %PathItem{
        post:
          action_operation(
            "extendAlertAck",
            "alert-action",
            "alert-action-result",
            "Extend an acknowledged alert's mute window"
          )
      },
      "/api/v1/alerts/{id}/clear-ack" => %PathItem{
        post:
          action_operation(
            "clearAlertAck",
            nil,
            "alert-action-result",
            "Clear an alert's acknowledgement"
          )
      },
      "/api/v1/alerts/{id}/resolve" => %PathItem{
        post: action_operation("resolveAlert", nil, "alert-action-result", "Resolve an alert")
      },
      "/api/v1/projects/{id}/intent/pause" => %PathItem{
        post:
          action_operation(
            "pauseProjectIntent",
            nil,
            "intent-action-result",
            "Pause a project's deploy pipeline"
          )
      },
      "/api/v1/projects/{id}/intent/resume" => %PathItem{
        post:
          action_operation(
            "resumeProjectIntent",
            nil,
            "intent-action-result",
            "Resume a project's deploy pipeline"
          )
      },
      "/api/v1/push-devices" => %PathItem{
        get: operation("pushDevices", "push-device-list", "The caller's registered push devices"),
        post: push_device_register_operation(),
        delete: push_device_delete_operation()
      },
      # B-2317: the caller's own push preferences (self-scoped).
      "/api/v1/notification-preferences" => %PathItem{
        get:
          operation(
            "notificationPreferences",
            "notification-preference-list",
            "The caller's push preferences plus the valid categories and tiers"
          ),
        put: notification_preference_set_operation()
      },
      "/api/v1/notification-preferences/{id}" => %PathItem{
        delete: notification_preference_delete_operation()
      },
      # B-2291: the phone's approvals surface — ops_center proposals plus the
      # forge's ephemeral gate cards. Admin-only.
      "/api/v1/approvals" => %PathItem{
        get:
          operation(
            "approvals",
            "approvals-surface",
            "Pending approvals: proposals + forge gate cards"
          )
      },
      "/api/v1/situations/{id}/label" => %PathItem{post: situation_label_operation()},
      "/api/v1/approvals/proposals/{id}/approve" => %PathItem{
        post:
          decision_operation(
            "approveProposal",
            "proposal-summary",
            "Approve an awaiting proposal (reason required)"
          )
      },
      "/api/v1/approvals/proposals/{id}/reject" => %PathItem{
        post:
          decision_operation(
            "rejectProposal",
            "proposal-summary",
            "Reject an awaiting proposal (reason required)"
          )
      },
      "/api/v1/approvals/gate/{id}/resolve" => %PathItem{
        post: gate_resolve_operation()
      }
    }
  end

  defp operation(operation_id, schema_name, summary) do
    %Operation{
      operationId: operation_id,
      summary: summary,
      tags: ["composite"],
      responses: %{
        "200" => %Response{
          description: "Success",
          content: %{
            "application/json" => %MediaType{schema: ref(schema_name)}
          }
        },
        "401" => %Response{
          description: "Unauthorized",
          content: %{
            "application/json" => %MediaType{schema: ref("errors")}
          }
        }
      }
    }
  end

  # B-159 mobile write verbs: an `id` path parameter, an optional JSON body
  # (acknowledge / extend-ack take one; clear, resolve, pause and resume take
  # none), and the status ladder the action controllers produce — 403 policy,
  # 404 absent row, 422 domain validation.
  defp action_operation(operation_id, request_schema, response_schema, summary) do
    %Operation{
      operationId: operation_id,
      summary: summary,
      tags: ["mobile-writes"],
      parameters: [
        %Parameter{
          name: "id",
          in: :path,
          required: true,
          description: "The alert UUID, or the project UUID for the intent levers",
          schema: uuid()
        }
      ],
      requestBody:
        request_schema &&
          %RequestBody{
            required: true,
            content: %{
              "application/json" => %MediaType{schema: ref(request_schema)}
            }
          },
      responses: %{
        "200" => %Response{
          description: "Success",
          content: %{"application/json" => %MediaType{schema: ref(response_schema)}}
        },
        "403" => error_response("Not authorized — the write verbs are admin-only"),
        "404" => error_response("No such alert, or no intent row for that project"),
        "422" => error_response("Domain validation failed (AckWindow bounds, cast)")
      }
    }
  end

  defp error_response(description) do
    %Response{
      description: description,
      content: %{"application/json" => %MediaType{schema: ref("api-error")}}
    }
  end

  # Approve/reject a proposal (B-2291): the reason is mandatory and the
  # resource's own policy re-checks approvability.
  # B-2620: the owner's one-click live verdict on a situation.
  defp situation_label_operation do
    %Operation{
      operationId: "labelSituation",
      summary: "Record the owner's live verdict on a situation (admin-only)",
      tags: ["composite"],
      requestBody: %RequestBody{
        required: true,
        content: %{"application/json" => %MediaType{schema: ref("situation-label-request")}}
      },
      responses: %{
        "200" => success_response("situation-label-result"),
        "403" => error_response("labelling situations is admin-only"),
        "404" => error_response("no such situation"),
        "422" => error_response("unknown verdict, or nothing to cite")
      }
    }
  end

  defp decision_operation(operation_id, result_schema, summary) do
    %Operation{
      operationId: operation_id,
      summary: summary,
      tags: ["composite"],
      requestBody: %RequestBody{
        required: true,
        content: %{
          "application/json" => %MediaType{schema: ref("approval-reason-request")}
        }
      },
      responses: %{
        "200" => success_response(result_schema),
        "403" => error_response("approvals are admin-only"),
        "404" => error_response("no such proposal (or not visible to you)"),
        "422" => error_response("missing/blank reason, or the proposal is not approvable under policy")
      }
    }
  end

  # Resolve a forge gate card: the caller's own credential is forwarded as
  # X-OpsCenter-Key, so the actor the forge records is the real human.
  defp gate_resolve_operation do
    %Operation{
      operationId: "resolveGateCard",
      summary: "Approve or deny a forge gate card (the caller's credential is forwarded)",
      tags: ["composite"],
      requestBody: %RequestBody{
        required: true,
        content: %{
          "application/json" => %MediaType{schema: ref("gate-decision-request")}
        }
      },
      responses: %{
        "200" => success_response("gate-decision-result"),
        "403" => error_response("approvals are admin-only"),
        "404" => error_response("no pending gate card with that id (already resolved, or timed out)"),
        "502" => error_response("the forge is unreachable, or rejected the forwarded credential")
      }
    }
  end

  @doc """
  The composite wire schemas, keyed by component name.
  """
  @spec composite_schemas() :: %{String.t() => Schema.t()}
  def composite_schemas do
    %{
      "drift-row-list" => drift_row_list(),
      "drift-row" => drift_row(),
      "mission-control" => mission_control(),
      "mc-status" => mc_status(),
      "mc-situations" => mc_situations(),
      "mc-situation" => mc_situation(),
      "mc-needs-you" => mc_needs_you(),
      "mc-automation" => mc_automation(),
      "mc-changes" => mc_changes(),
      "mc-fleet-host" => mc_fleet_host(),
      "mc-agreement" =>
        obj(%{
          "pairs" => int(),
          "agree" => int(),
          "rate" => %Schema{type: :number, nullable: true},
          "owner_labels" => int(),
          "disagreements" =>
            arr(
              obj(%{
                "situation_id" => uuid(),
                "title" => str_nil(),
                "rule" => str(),
                "sage" => str(),
                "owner" => str(),
                "owner_note" => str_nil()
              })
            )
        }),
      "situation-label-request" => %Schema{
        type: :object,
        required: [:verdict],
        properties: %{
          verdict: %Schema{
            type: :string,
            enum: ~w(true_positive noise duplicate known benign_change)
          },
          note: %Schema{type: :string, nullable: true}
        }
      },
      "situation-label-result" =>
        obj(%{
          "situation_id" => uuid(),
          "verdict" => str(),
          "status" => str(),
          "disposition" => str_nil()
        }),
      "mc-row" => mc_row(),
      "project" => project(),
      "project-intent" => project_intent(),
      "replica-state" => replica_state(),
      "build-artifact" => build_artifact(),
      "alert-summary" => alert_summary(),
      "reconciler-decision" => reconciler_decision(),
      "project-summary" => project_summary(),
      "now-band" => now_band(),
      "soon-band" => soon_band(),
      "build-queue-item" => build_queue_item(),
      "deployment" => deployment(),
      "capacity-pressure" => capacity_pressure(),
      "group-rollup" => group_rollup(),
      "me" => me(),
      "me-project" => me_project(),
      "alert-action" => alert_action(),
      "alert-action-result" => alert_action_result(),
      "intent-action-result" => intent_action_result(),
      "api-error" => api_error(),
      "push-device-list" => push_device_list(),
      "push-device" => push_device(),
      "push-device-register" => push_device_register(),
      "notification-preference" => notification_preference(),
      "notification-preference-list" => notification_preference_list(),
      "notification-preference-set" => notification_preference_set(),
      "approvals-surface" => approvals_surface(),
      "proposal-summary" => proposal_summary(),
      "gate-card" => gate_card(),
      "approval-reason-request" => approval_reason_request(),
      "gate-decision-request" => gate_decision_request(),
      "gate-decision-result" => gate_decision_result(),
      "gate-decision-row" => gate_decision_row()
    }
  end

  defp drift_row_list do
    obj(%{"data" => arr(ref("drift-row"))})
  end

  defp drift_row do
    obj(%{
      "project_slug" => str_nil(),
      "desired_version" => str_nil(),
      "desired_config_hash" => str_nil(),
      "artifact_status" => enum_nil(artifact_status_values()),
      "server_name" => str(),
      "observed_version" => str_nil(),
      "observed_config_hash" => str_nil(),
      "health" => enum(drift_health_values()),
      "last_heartbeat_at" => dt_nil(),
      "last_apply_attempted_at" => dt_nil(),
      "paused" => bool(),
      "disk_pct" => num_nil(),
      "disk_used_mb" => num_nil(),
      "disk_total_mb" => num_nil(),
      "mem_pct" => num_nil(),
      "mem_used_mb" => num_nil(),
      "mem_total_mb" => num_nil(),
      "resource_health" => resource_health(),
      "migrations_pending" => num_nil(),
      "decision" => enum_nil(decision_values()),
      "decision_reason" => str_nil(),
      "swap_phase" => enum_nil(swap_phase_values()),
      "swap_target_version" => str_nil(),
      "last_swap_error" => str_nil(),
      "last_swap_phase_at" => dt_nil(),
      "github_sha" => str_nil(),
      "github_error" => str_nil(),
      "github_drift" => bool()
    })
  end

  defp mission_control do
    obj(%{
      "projects" => arr(ref("project")),
      "rows" => arr(ref("mc-row")),
      "active_alerts" => arr(ref("alert-summary")),
      "project_summaries" => arr(ref("project-summary")),
      "groups" => arr(ref("group-rollup")),
      "now" => ref("now-band"),
      "soon" => ref("soon-band"),
      "total_replicas" => int(),
      # B-2495 phase (a), additive.
      "status" => ref("mc-status"),
      "situations" => ref("mc-situations"),
      "needs_you" => ref("mc-needs-you"),
      # B-2495 phase (b), additive.
      "automation" => ref("mc-automation"),
      "changes" => ref("mc-changes"),
      # B-2495 phase (c), additive.
      "fleet" => arr(ref("mc-fleet-host")),
      # B-2620, additive.
      "agreement" => ref("mc-agreement")
    })
  end

  defp free_obj, do: %Schema{type: :object, additionalProperties: true}
  defp int_nil, do: %Schema{type: :integer, nullable: true}

  defp mc_status do
    obj(%{
      "worst_band" => str_nil(),
      "p1" => int(),
      "p2" => int(),
      "needs_you" => int(),
      "in_flight" => int(),
      "paused" => int(),
      "projects_down" => arr(str())
    })
  end

  defp mc_situations, do: obj(%{"top" => arr(ref("mc-situation")), "more" => int(), "p4_count" => int()})

  defp mc_situation do
    obj(%{
      "id" => uuid(),
      "key" => str(),
      "band" => str(),
      "score" => int_nil(),
      "title" => str_nil(),
      "rule" => str(),
      "projects" => arr(str()),
      "blast_radius" => int(),
      "why" => arr(str()),
      "ownership" => str(),
      "shadow_verdict" => str_nil(),
      "shadow_note" => str_nil(),
      "disposition" => str_nil(),
      "factors" => arr(free_obj()),
      "ownership_evidence" => free_obj(),
      "change_linked" => bool(),
      "first_seen_at" => dt_nil()
    })
  end

  defp mc_automation do
    outcomes =
      ~w(total executed awaiting rejected in_progress failed_refused failed_error failed_stale_target)

    obj(%{
      "claims" =>
        obj(%{
          "rows" =>
            arr(
              obj(%{
                "id" => uuid(),
                "project" => str_nil(),
                "category" => str(),
                "claimant" => str(),
                "phase" => str(),
                "state" => str(),
                "claimed_at" => dt()
              })
            ),
          "total" => int(),
          "by_phase" => free_obj(),
          "stalled" => int()
        }),
      "builds" =>
        arr(
          obj(%{
            "project" => str_nil(),
            "status" => str(),
            "step" => str_nil(),
            "source_ref" => str_nil(),
            "since" => dt_nil()
          })
        ),
      "swaps" =>
        arr(
          obj(%{
            "project" => str_nil(),
            "server" => str_nil(),
            "placement" => str(),
            "phase" => str_nil(),
            "target_version" => str_nil(),
            "started_at" => dt_nil()
          })
        ),
      "proposals_7d" => obj(Map.new(outcomes, &{&1, int()}))
    })
  end

  defp mc_changes do
    obj(%{
      "rows" =>
        arr(
          obj(%{
            "at" => dt(),
            "change" => str(),
            "project" => str_nil(),
            "server" => str_nil(),
            "summary" => str()
          })
        ),
      "total" => int(),
      "by_change" => free_obj(),
      "failed_builds" =>
        arr(
          obj(%{
            "project" => str_nil(),
            "source_ref" => str_nil(),
            "at" => dt(),
            "error" => str_nil()
          })
        ),
      "linked_situations" => arr(obj(%{"id" => uuid(), "band" => str(), "title" => str_nil()}))
    })
  end

  defp mc_fleet_host do
    num_nil = %Schema{type: :number, nullable: true}

    obj(%{
      "name" => str(),
      "band" => str_nil(),
      "situation_count" => int(),
      "projects" => arr(obj(%{"slug" => str(), "band" => str_nil(), "user_facing" => bool()})),
      "databases" => arr(str()),
      "services" => arr(obj(%{"name" => str(), "criticality" => str()})),
      "metrics" => free_obj(),
      "psi" => %Schema{
        type: :object,
        nullable: true,
        properties: %{"value" => num_nil, "project" => str_nil()}
      }
    })
  end

  defp mc_proposal_props do
    %{
      "id" => uuid(),
      "tool_name" => str(),
      "scope_key" => str_nil(),
      "risk_level" => str_nil(),
      "diagnosis" => str_nil(),
      "inserted_at" => dt(),
      "outcome" => str_nil()
    }
  end

  defp mc_needs_you do
    counts = ~w(approvals refused situations findings expiring_acks incidents questions assigned)

    obj(%{
      "approvals" => arr(obj(Map.put(mc_proposal_props(), "incident", incident_context()))),
      "refused" => arr(obj(Map.put(mc_proposal_props(), "failure_class", str()))),
      "situations" => arr(ref("mc-situation")),
      "findings" => arr(obj(%{"number" => str(), "title" => str(), "source" => str_nil()})),
      "expiring_acks" =>
        arr(
          obj(%{
            "id" => uuid(),
            "service_name" => str(),
            "alert_type" => str(),
            "until" => dt(),
            "reason" => str_nil()
          })
        ),
      "incidents" =>
        arr(
          obj(%{
            "id" => uuid(),
            "scope_key" => str_nil(),
            "opened_at" => dt_nil(),
            "severity" => str_nil()
          })
        ),
      # B-78, additive.
      "questions" => arr(obj(%{"number" => str(), "title" => str(), "asked_at" => dt()})),
      # B-5425, additive: tickets assigned to the caller and not answered yet.
      "assigned" => arr(obj(%{"number" => str(), "title" => str(), "assigned_at" => dt()})),
      "findings_older" => int(),
      "count" => int(),
      "counts" => obj(Map.new(counts, &{&1, int()}))
    })
  end

  defp mc_row do
    obj(%{
      "project" => ref_nil("project"),
      "project_name" => str_nil(),
      "project_slug" => str_nil(),
      "intent" => ref("project-intent"),
      "artifact" => ref_nil("build-artifact"),
      "server_name" => str(),
      "replica" => ref_nil("replica-state"),
      "decision" => ref_nil("reconciler-decision"),
      "state" => enum(mc_state_values())
    })
  end

  defp project do
    obj(%{
      "id" => uuid(),
      "name" => str(),
      "slug" => str(),
      "mission_group" => str_nil(),
      "updated_at" => dt()
    })
  end

  defp project_intent do
    obj(%{
      "id" => uuid(),
      "project_id" => uuid(),
      "desired_version" => str_nil(),
      "desired_config_hash" => str_nil(),
      "desired_source_ref" => str_nil(),
      "source_branch" => str_nil(),
      "replica_servers" => arr(str()),
      "paused" => bool(),
      "updated_at" => dt()
    })
  end

  defp replica_state do
    obj(%{
      "id" => uuid(),
      "project_id" => uuid(),
      "server_id" => uuid(),
      "health" => enum(replica_health_values()),
      "observed_version" => str_nil(),
      "observed_config_hash" => str_nil(),
      "last_heartbeat_at" => dt_nil(),
      "last_apply_attempted_at" => dt_nil(),
      "disk_used_mb" => num_nil(),
      "disk_total_mb" => num_nil(),
      "mem_used_mb" => num_nil(),
      "mem_total_mb" => num_nil(),
      "migrations_pending" => num_nil(),
      "swap_phase" => enum_nil(swap_phase_values()),
      "swap_target_version" => str_nil(),
      "last_swap_error" => str_nil(),
      "last_swap_phase_at" => dt_nil()
    })
  end

  defp build_artifact do
    obj(%{
      "id" => uuid(),
      "project_id" => uuid(),
      "artifact_hash" => str(),
      "status" => enum(artifact_status_values()),
      "present_on_servers" => arr(str())
    })
  end

  # The composite alert shape (`Serializer.alert/1`) differs from the JSON:API
  # `alert` resource schema: it flattens `first_failed_at` into `fired_at` and
  # carries `alert_type`/`status`. Named `alert-summary` so it does not
  # collide with the JSON:API resource schema in the same components map.
  defp alert_summary do
    obj(%{
      "id" => uuid(),
      "severity" => enum(alert_severity_values()),
      "service_name" => str_nil(),
      "alert_type" => str_nil(),
      "category" => enum(enum_values(Alert, :category)),
      "project_id" => uuid_nil(),
      "status" => enum(alert_status_values()),
      "message" => str(),
      "fired_at" => dt(),
      "inserted_at" => dt()
    })
  end

  # ── B-159 mobile write verbs ─────────────────────────────────────────────

  # Request body for acknowledge / extend-ack. `acknowledged_until` is a
  # required argument of the domain action; `ack_reason` is optional there
  # (the controller maps an absent key to nil), so it stays out of `required`
  # — a deliberate break from the response objects' every-property-required
  # style, which describes what the server *emits*, not what the client
  # *sends*.
  defp alert_action do
    %Schema{
      type: :object,
      properties: %{
        "acknowledged_until" => dt(),
        "ack_reason" => str_nil()
      },
      required: [:acknowledged_until],
      additionalProperties: false
    }
  end

  # The triage-relevant subset the alert action verbs return on 200 — the
  # same serializer style as `alert-summary`, with the ack fields present
  # but nullable (an un-acked alert carries nils there by design).
  defp alert_action_result do
    obj(%{
      "id" => uuid(),
      "service_name" => str_nil(),
      "alert_type" => str_nil(),
      "severity" => enum(alert_severity_values()),
      "status" => enum(alert_status_values()),
      "message" => str_nil(),
      "acknowledged_at" => dt_nil(),
      "acknowledged_until" => dt_nil(),
      "ack_reason" => str_nil()
    })
  end

  defp intent_action_result do
    obj(%{
      "status" => str(),
      "message" => str_nil()
    })
  end

  defp api_error do
    obj(%{
      "error" => str()
    })
  end

  defp reconciler_decision do
    obj(%{
      "id" => uuid(),
      "project_id" => uuid(),
      "server_id" => uuid(),
      "decision" => enum(decision_values()),
      "reason" => str_nil(),
      "metadata" => %Schema{type: :object, additionalProperties: true},
      "inserted_at" => dt()
    })
  end

  defp project_summary do
    obj(%{
      "project" => ref("project"),
      "intent" => ref_nil("project-intent"),
      "replica_count" => int(),
      "states" => arr(str()),
      "pill" => enum(pill_values()),
      "pending" => pending_update(),
      "last_updated_at" => dt()
    })
  end

  # B-5112: what is on its way to the project (`OpsCenter.PendingUpdates`).
  defp pending_update do
    %Schema{
      allOf: [
        obj(%{
          "kind" => enum(["release", "github", "hold"]),
          "label" => str(),
          "version" => str_nil(),
          "step" => %Schema{
            type: :string,
            nullable: true,
            enum: ["awaiting_approval", "waiting_for", "starting", "applied", nil]
          },
          "waiting_for" => str_nil(),
          "sha" => str_nil(),
          "hold" => %Schema{
            allOf: [
              obj(%{
                "decision" => enum(Enum.map(OpsCenter.PendingUpdates.holds(), &Atom.to_string/1)),
                "until" => %Schema{type: :string, format: "date-time", nullable: true}
              })
            ],
            nullable: true
          }
        })
      ],
      nullable: true
    }
  end

  defp now_band do
    obj(%{
      "drift" => arr(ref("mc-row")),
      "down" => arr(ref("mc-row")),
      "paused" => arr(ref("mc-row")),
      "alerts" => arr(ref("alert-summary")),
      "alert_tone" => enum(["error", "warning", "info", "success"]),
      "alert_count" => int()
    })
  end

  defp soon_band do
    obj(%{
      "awaiting_artifact" => arr(pair("intent", "project-intent", "project")),
      "partial_distribution" => arr(pair("artifact", "build-artifact", "project")),
      "queue_depth" => int(),
      "building_count" => int(),
      "active_builds" => arr(pair("queue", "build-queue-item", "project")),
      "failed_builds_24h" => arr(pair("queue", "build-queue-item", "project")),
      "failed_deploys_24h" => arr(pair("deploy", "deployment", "project")),
      "flapping" => arr(pair("decision", "reconciler-decision", "project")),
      "capacity_pressure" => arr(ref("capacity-pressure"))
    })
  end

  defp build_queue_item do
    obj(%{
      "id" => uuid(),
      "project_id" => uuid(),
      "status" => str(),
      "source_ref" => str(),
      "current_step" => str_nil(),
      "error_message" => str_nil(),
      "finished_at" => dt_nil()
    })
  end

  defp deployment do
    obj(%{
      "id" => uuid(),
      "project_id" => uuid(),
      "version" => str(),
      "status" => str(),
      "error_message" => str_nil(),
      "started_at" => dt_nil(),
      # ── Enumerations ──────────────────────────────────────────────────────────
      #
      # Read from the domain wherever the value is stored on a row, so the spec
      # cannot fall behind the server. See the moduledoc.
      "completed_at" => dt_nil()
    })
  end

  defp capacity_pressure do
    obj(%{
      "project_slug" => str_nil(),
      "server_name" => str_nil(),
      "disk_pct" => num(),
      "mem_pct" => num(),
      "max_pct" => num()
    })
  end

  defp group_rollup do
    obj(%{
      # ── Push devices (B-160) ──────────────────────────────────────────────────
      "family" => str(),
      "name" => str(),
      "pill" => enum(pill_values()),
      "count" => int(),
      "member_slugs" => arr(str())
    })
  end

  defp me do
    obj(%{
      # B-3026: the phone needs the user id to join `operator:<user_id>`.
      "id" => str(),
      "email" => str(),
      "platform_role" => str(),
      "status" => str(),
      "projects" => arr(ref("me-project"))
    })
  end

  defp me_project do
    # ── Schema builders ───────────────────────────────────────────────────────
    obj(%{
      "slug" => str_nil(),
      "name" => str_nil(),
      "role" => str_nil()
    })
  end

  @doc """
  The `ReconcilerDecision.decision` values, straight from the domain constraint.
  """

  @spec decision_values() :: [String.t()]
  def decision_values, do: enum_values(ReconcilerDecision, :decision)

  @doc """
  The `ReplicaState.health` values, straight from the domain constraint.
  """
  @spec replica_health_values() :: [String.t()]
  def replica_health_values, do: enum_values(ReplicaState, :health)

  @doc """
  The `BuildArtifact.status` values, straight from the domain constraint.
  """
  @spec artifact_status_values() :: [String.t()]
  def artifact_status_values, do: enum_values(BuildArtifact, :status)

  @doc """
  The `SwapAttempt.phase` values, straight from the domain constraint.
  """
  @spec swap_phase_values() :: [String.t()]

  def swap_phase_values, do: enum_values(SwapAttempt, :phase)

  @doc """
  The `Alert.severity` values, straight from the domain constraint.
  """
  @spec alert_severity_values() :: [String.t()]
  def alert_severity_values, do: enum_values(Alert, :severity)

  @doc """
  The `Alert.status` values, straight from the domain constraint.
  """
  @spec alert_status_values() :: [String.t()]
  def alert_status_values, do: enum_values(Alert, :status)

  @doc """
  The drift row's `health` union: the replica's own health, plus the two
  values the drift context derives when there is no replica row at all.

  `:n_a` is a paused intent (no replica is expected — the absence is not
  drift); `:missing` is an unpaused intent with no replica (real drift).
  """
  @spec drift_health_values() :: [String.t()]
  def drift_health_values do
    replica_health_values() ++ ["n_a", "missing"]
  end

  @doc """
  The mission-control row `state` union, derived by
  `OpsCenter.MissionControl` from the intent and the replica's health.
  """
  @spec mc_state_values() :: [String.t()]
  def mc_state_values do
    ["converged", "drift", "down", "missing", "paused", "degraded", "unknown"]
  end

  @doc """
  The per-project rollup `pill` union, derived by `OpsCenter.MissionControl`.
  """
  @spec pill_values() :: [String.t()]
  def pill_values do
    ["down", "drift", "warn", "updating", "paused", "no_intent", "no_replicas", "ok"]
  end

  defp enum_values(resource, attribute) do
    resource
    |> Ash.Resource.Info.attribute(attribute)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
    |> Enum.map(&to_string/1)
  end

  @doc """
  The `push-device` `platform` values, straight from the resource's
  `one_of` constraint.
  """
  @spec push_platform_values() :: [String.t()]
  def push_platform_values do
    # ── Approvals (B-2291) ────────────────────────────────────────────────────
    enum_values(PushDevice, :platform)
  end

  @doc """
  The `proposal-summary` `risk_level` values, straight from the resource's
  `one_of` constraint (B-2291).
  """
  @spec risk_level_values() :: [String.t()]
  def risk_level_values do
    enum_values(AgentActionProposal, :risk_level)
  end

  defp push_device_register_operation do
    %Operation{
      operationId: "registerPushDevice",
      summary: "Register or re-register this install for push alerts (idempotent upsert)",
      tags: ["composite"],
      requestBody: %RequestBody{
        required: true,
        content: %{
          "application/json" => %MediaType{schema: ref("push-device-register")}
        }
      },
      responses: %{
        "200" => success_response("push-device"),
        "401" => error_response("Unauthorized"),
        "422" => error_response("Invalid registration — token claimed by another account, or a bad platform")
      }
    }
  end

  defp push_device_delete_operation do
    %Operation{
      operationId: "deletePushDevice",
      summary: "Remove the caller's registered push device",
      tags: ["composite"],
      responses: %{
        "204" => %Response{description: "Deleted"},
        "401" => error_response("Unauthorized"),
        "404" => error_response("push device not found (including someone else's device)")
      }
    }
  end

  defp notification_preference_set_operation do
    %Operation{
      operationId: "setNotificationPreference",
      summary: "Create or replace the caller's preference for one project (or the default row)",
      tags: ["composite"],
      requestBody: %RequestBody{
        required: true,
        content: %{"application/json" => %MediaType{schema: ref("notification-preference-set")}}
      },
      responses: %{
        "200" => success_response("notification-preference"),
        "401" => error_response("Unauthorized"),
        "422" => error_response("Unknown project, or an invalid tier or category")
      }
    }
  end

  defp notification_preference_delete_operation do
    %Operation{
      operationId: "deleteNotificationPreference",
      summary: "Drop one of the caller's preference rows",
      tags: ["composite"],
      responses: %{
        "204" => %Response{description: "Deleted"},
        "401" => error_response("Unauthorized"),
        "404" => error_response("preference not found (including someone else's)")
      }
    }
  end

  defp success_response(schema_name) do
    %Response{
      description: "Success",
      content: %{"application/json" => %MediaType{schema: ref(schema_name)}}
    }
  end

  # `project` null = the caller's default row; `categories` null = all.
  defp notification_preference do
    obj(%{
      "id" => uuid(),
      "project" => str_nil(),
      "min_tier" => enum(enum_values(NotificationPreference, :min_tier)),
      "categories" => %Schema{type: :array, items: str(), nullable: true},
      "include_affected" => bool()
    })
  end

  defp notification_preference_list do
    obj(%{
      "data" => arr(ref("notification-preference")),
      "categories" => arr(str()),
      "tiers" => arr(str())
    })
  end

  # Request body: every field optional (min_tier defaults to notify).
  defp notification_preference_set do
    %Schema{
      type: :object,
      properties: %{
        "project" => str_nil(),
        "min_tier" => enum(enum_values(NotificationPreference, :min_tier)),
        "categories" => %Schema{type: :array, items: str(), nullable: true},
        "include_affected" => bool()
      },
      additionalProperties: false
    }
  end

  defp push_device_list do
    obj(%{"data" => arr(ref("push-device"))})
  end

  defp approvals_surface do
    obj(%{
      "gate_cards_available" => bool(),
      "proposals" => arr(ref("proposal-summary")),
      "gate_cards" => arr(ref("gate-card")),
      # B-2291 feedback: decided gate cards from the forge's history feed
      "recent" => arr(ref("gate-decision-row"))
    })
  end

  defp gate_decision_row do
    obj(%{
      "approval_id" => uuid_nil(),
      "session_id" => uuid_nil(),
      "tool" => str_nil(),
      "decision" => str(),
      "actor" => str_nil(),
      "reason" => str_nil(),
      "at" => dt_nil()
    })
  end

  defp proposal_summary do
    obj(%{
      "id" => uuid(),
      "tool_name" => str_nil(),
      "diagnosis" => str_nil(),
      "proposed_action" => str_nil(),
      "risk_level" => enum_nil(risk_level_values()),
      "status" => str(),
      "trigger_type" => str_nil(),
      "trigger_id" => str_nil(),
      "created_by_email" => str_nil(),
      "created_at" => dt_nil(),
      "approved_by_email" => str_nil(),
      "approval_reason" => str_nil(),
      # B-2556: the linked situation/alert of an incident restart; null otherwise.
      "incident" => incident_context()
    })
  end

  defp incident_context, do: %Schema{type: :object, additionalProperties: true, nullable: true}

  # The forge card's preview is tool-shaped (fs_write: path/old/new;
  # deps_update: version_changes) — declared free-form rather than lied
  # about; the phone renders per-tool.
  defp gate_card do
    %Schema{
      type: :object,
      properties: %{
        "approval_id" => uuid(),
        "session_id" => str(),
        "tool" => str(),
        "preview" => %Schema{type: :object, additionalProperties: true, nullable: true},
        "requested_at" => dt(),
        "expires_at" => dt_nil(),
        "run" => %Schema{type: :object, additionalProperties: true, nullable: true}
      },
      required: [:approval_id, :session_id, :tool, :requested_at],
      additionalProperties: false
    }
  end

  defp approval_reason_request do
    %Schema{
      type: :object,
      properties: %{
        "approval_reason" => %Schema{
          type: :string,
          description: "Why — mandatory, recorded on the proposal"
        }
      },
      required: [:approval_reason],
      additionalProperties: false
    }
  end

  defp gate_decision_request do
    %Schema{
      type: :object,
      properties: %{
        "decision" => %Schema{type: :string, enum: ["approved", "denied"]}
      },
      required: [:decision],
      additionalProperties: false
    }
  end

  defp gate_decision_result do
    obj(%{
      "approval_id" => str(),
      "decision" => %Schema{type: :string, enum: ["approved", "denied"]},
      "actor" => str()
    })
  end

  # Every key the PushDevicesController emits, nulls included (see the
  # note above `obj/1`).
  defp push_device do
    obj(%{
      "id" => uuid(),
      "platform" => enum(push_platform_values()),
      "label" => str_nil(),
      "expo_push_token" => str(),
      "last_seen_at" => dt_nil(),
      "revoked_at" => dt_nil()
    })
  end

  # Registration request. `platform`/`label` are optional on the wire — the
  # server defaults platform to `android` and label to `nil`.
  defp push_device_register do
    %Schema{
      type: :object,
      properties: %{
        "expo_push_token" => %Schema{
          type: :string,
          description: "Expo Push token (getDevicePushTokenAsync), the install's identity"
        },
        "platform" => enum(push_platform_values()),
        "label" => str_nil()
      },
      required: [:expo_push_token],
      additionalProperties: false
    }
  end

  # Every composite object is built by the Serializer, which emits every key
  # unconditionally (a missing value is `null`, not an absent key). So every
  # property is required — declaring them optional would make the generated
  # client types carry `| undefined` for fields the server always sends,
  # and would tell anyone reading the spec a lie.
  #
  # The keys are this module's own literal schema property names, never
  # request input, so the atoms are bounded. Skipped inline rather than in
  # .sobelow-skips, whose file:LINE key broke on every schema added above it.
  # sobelow_skip ["DOS.StringToAtom"]
  defp obj(properties) do
    %Schema{
      type: :object,
      properties: properties,
      required: properties |> Map.keys() |> Enum.map(&String.to_atom/1),
      additionalProperties: false
    }
  end

  defp arr(items), do: %Schema{type: :array, items: items}

  defp pair(key, left, right) do
    obj(%{key => ref(left), "project" => ref_nil(right)})
  end

  defp ref(name), do: %Reference{"$ref": "#/components/schemas/#{name}"}

  defp ref_nil(name), do: %Schema{allOf: [ref(name)], nullable: true}

  defp str, do: %Schema{type: :string}

  defp str_nil, do: %Schema{type: :string, nullable: true}

  defp uuid, do: %Schema{type: :string, format: "uuid"}

  defp uuid_nil, do: %Schema{type: :string, format: "uuid", nullable: true}

  defp dt, do: %Schema{type: :string, format: "date-time"}

  defp dt_nil, do: %Schema{type: :string, format: "date-time", nullable: true}

  defp num, do: %Schema{type: :number}

  defp num_nil, do: %Schema{type: :number, nullable: true}

  defp int, do: %Schema{type: :integer}

  defp bool, do: %Schema{type: :boolean}

  defp enum(values), do: %Schema{type: :string, enum: values}

  defp enum_nil(values), do: %Schema{type: :string, enum: values, nullable: true}

  # `resource_health` is `{level, breakdown}` on the wire — a two-element
  # array whose first element is the worst level and whose second is the
  # per-metric breakdown.
  defp resource_health do
    %Schema{
      type: :array,
      nullable: true,
      items: %Schema{
        oneOf: [
          %Schema{type: :string, enum: ["crit", "warn", "ok", "unknown"]},
          %Schema{type: :object, additionalProperties: %Schema{type: :number, nullable: true}}
        ]
      }
    }
  end
end

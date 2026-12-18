defmodule OpsCenterWeb.Api.V1.WatchController do
  @moduledoc """
  B-3015: the fenix 8 Pro surface.

  Three read shapes and one write verb, all behind a watch-scoped credential
  (`WatchAuth`) and all admin-only:

    * `GET /api/v1/watch/snapshot` — verdict, counts, top gate and a compact
      pulse in one round trip.
    * `GET /api/v1/watch/approvals` — slim gate cards and proposals.
    * `GET /api/v1/watch/approvals/:id` — a whitelisted, redacted detail.
    * `POST /api/v1/watch/approvals/:id/decision` — approve/reject with a
      preset reason.

  Nothing here returns a forge gate preview. The phone's endpoint proxies it
  verbatim because the phone can render command text; a watch cannot, and a
  shoulder-surfed wrist is a worse place for a secret. The server also owns
  `watch_action`: merge/PR gates and destructive proposals are `phone_only`
  and the watch cannot upgrade them.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Integrations.CodingAgent, as: Client
  alias OpsCenter.MissionControl
  alias OpsCenter.PulseVerdict
  alias OpsCenterWeb.Api.V1.Serializer

  require Logger

  @phone_only_gate_patterns [
    ~r/merge/i,
    ~r/pull.?request/i,
    ~r/^pr_/i,
    ~r/push/i,
    ~r/tag/i,
    ~r/release/i,
    ~r/force/i
  ]

  @reason_text %{
    "looks_good" => "looks good",
    "reviewed" => "reviewed on watch",
    "needs_phone" => "needs phone",
    "not_now" => "not now",
    "unsafe" => "unsafe to approve"
  }

  @reason_keys ["looks_good", "reviewed", "needs_phone", "not_now", "unsafe"]

  # B-3014: the forge resolves a watch credential through this endpoint
  # (instead of /api/v1/me) so the watch token stays scoped to watch/*.
  def me(conn, _params) do
    admin_conn(conn, fn ->
      json(conn, OpsCenterWeb.Api.V1.MeController.identity(conn.assigns.current_user))
    end)
  end

  def snapshot(conn, _params) do
    admin_conn(conn, fn ->
      user = conn.assigns.current_user
      now = DateTime.utc_now()
      {infra, forge_available, forge, active_alerts} = pulse_sections(user, conn)
      {gate_cards, gates_available} = gate_cards(conn)

      gates =
        gate_cards
        |> Enum.map(&slim_gate(&1, now))
        |> sort_gates()

      proposals = user |> proposals() |> Enum.map(&slim_proposal(&1, now))

      json(conn, %{
        "generated_at" => DateTime.to_iso8601(now),
        "server_now" => DateTime.to_iso8601(now),
        "verdict" => PulseVerdict.compose(infra, forge, forge_available),
        "counts" => %{
          "gate_cards" => length(gates),
          "proposals" => length(proposals),
          "alerts" => infra["active_alerts"] || 0,
          "drift" => infra["drift"] || 0,
          "down" => infra["down"] || 0
        },
        "top_gate" => List.first(gates),
        "pulse" => compact_pulse(forge, forge_available),
        "agents" => agents_list(forge),
        "ops" => %{
          "alerts" => Enum.map(active_alerts, &slim_alert/1),
          "drift" => infra["drift"] || 0,
          "down" => infra["down"] || 0,
          "paused" => infra["paused"] || 0
        },
        "gate_cards_available" => gates_available
      })
    end)
  end

  def approvals(conn, _params) do
    admin_conn(conn, fn ->
      user = conn.assigns.current_user
      now = DateTime.utc_now()
      {gate_cards, gates_available} = gate_cards(conn)

      json(conn, %{
        "generated_at" => DateTime.to_iso8601(now),
        "gate_cards_available" => gates_available,
        "gate_cards" => gate_cards |> Enum.map(&slim_gate(&1, now)) |> sort_gates(),
        "proposals" => user |> proposals() |> Enum.map(&slim_proposal(&1, now))
      })
    end)
  end

  def show(conn, %{"id" => id} = params) do
    admin_conn(conn, fn ->
      user = conn.assigns.current_user

      case params["kind"] do
        "proposal" -> show_proposal(conn, user, id)
        "gate" -> show_gate(conn, id)
        _ -> detect_and_show(conn, user, id)
      end
    end)
  end

  def decide(conn, %{"id" => id, "decision" => decision} = params) do
    admin_conn(conn, fn ->
      # ── reads ─────────────────────────────────────────────────────────────────
      with {:ok, decision} <- normalize_decision(decision),
           {:ok, kind} <- normalize_kind(params["kind"], conn, id) do
        case kind do
          "proposal" -> decide_proposal(conn, id, decision, params)
          "gate" -> decide_gate(conn, id, decision)
        end
      else
        {:error, message} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{"error" => message})
      end
    end)
  end

  def decide(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => ~s{id and decision ("approve" or "reject") are required}})
  end

  defp detect_and_show(conn, user, id) do
    case Ash.get(AgentActionProposal, id, actor: user) do
      {:ok, proposal} -> show_proposal(conn, user, proposal)
      _ -> show_gate(conn, id)
    end
  end

  defp show_proposal(conn, user, id) when is_binary(id) do
    case Ash.get(AgentActionProposal, id, actor: user) do
      {:ok, proposal} -> show_proposal(conn, user, proposal)
      _ -> not_found(conn, "no such proposal (or not visible to you)")
    end
  end

  defp show_proposal(conn, _user, %AgentActionProposal{} = proposal) do
    now = DateTime.utc_now()

    json(conn, %{
      "id" => proposal.id,
      "kind" => "proposal",
      "title" => proposal.tool_name || "action",
      "project" => proposal_project(proposal),
      "agent" => proposal.created_by_email,
      "risk" => to_string(proposal.risk_level),
      "watch_action" => proposal_watch_action(proposal),
      "status" => to_string(proposal.status),
      "created_at" => iso(proposal.inserted_at),
      "age_seconds" => age(proposal.inserted_at, now),
      "proposed_action" => truncate(proposal.proposed_action, 320),
      "diagnosis" => truncate(proposal.diagnosis, 320),
      "reason_keys" => @reason_keys,
      "preview_redacted" => true
    })
  end

  # ── decisions ─────────────────────────────────────────────────────────────

  defp show_gate(conn, id) do
    now = DateTime.utc_now()

    case gate_cards(conn) do
      {cards, true} ->
        case Enum.find(cards, &(&1["approval_id"] == id)) do
          nil -> not_found(conn, "no pending gate card with that id")
          card -> json(conn, gate_detail(card, now))
        end

      {_cards, false} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{"error" => "cannot reach the coding-agent service right now"})
    end
  end

  defp decide_proposal(conn, id, decision, params) do
    user = conn.assigns.current_user

    case Ash.get(AgentActionProposal, id, actor: user) do
      {:ok, proposal} ->
        cond do
          proposal.status != :awaiting_approval ->
            json(conn, %{
              "id" => id,
              "kind" => "proposal",
              "decision" => Atom.to_string(decision),
              "status" => "already_decided",
              "already" => true
            })

          proposal_watch_action(proposal) == "phone_only" ->
            conn
            |> put_status(:forbidden)
            |> json(%{"error" => "this proposal must be decided on the phone"})

          true ->
            apply_proposal_decision(conn, proposal, decision, params)
        end

      _ ->
        not_found(conn, "no such proposal (or not visible to you)")
    end
  end

  defp apply_proposal_decision(conn, proposal, decision, params) do
    user = conn.assigns.current_user
    action = if decision == :approve, do: :approve, else: :reject

    case reason_for(decision, params["reason_key"]) do
      {:ok, reason_text} ->
        reason =
          "#{verb(decision)} via Garmin watch (#{device_label(conn)}): #{reason_text}"

        case Ash.update(proposal, %{approval_reason: reason}, action: action, actor: user) do
          {:ok, updated} ->
            Logger.info(
              "watch decision: #{user.email} #{verb(decision)} proposal #{proposal.id} " <>
                "from device #{conn.assigns.watch_device.id}"
            )

            json(conn, %{
              "id" => proposal.id,
              "kind" => "proposal",
              "decision" => Atom.to_string(decision),
              "status" => to_string(updated.status),
              "reason" => reason,
              "via" => "garmin-watch"
            })

          {:error, error} ->
            Logger.warning("watch proposal decision failed: #{inspect(error)}")

            conn
            |> put_status(:unprocessable_entity)
            |> json(%{"error" => "the proposal is not decididable under policy"})
        end

      {:error, message} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{"error" => message})
    end
  end

  defp decide_gate(conn, id, decision) do
    case gate_cards(conn) do
      {cards, true} ->
        case Enum.find(cards, &(&1["approval_id"] == id)) do
          nil ->
            json(conn, %{
              "id" => id,
              "kind" => "gate",
              "decision" => Atom.to_string(decision),
              "status" => "already_decided",
              "already" => true
            })

          card ->
            if gate_watch_action(card["tool"]) == "phone_only" do
              conn
              |> put_status(:forbidden)
              |> json(%{"error" => "this gate must be decided on the phone"})
            else
              resolve_gate(conn, id, decision)
            end
        end

      {_cards, false} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{"error" => "cannot reach the coding-agent service right now"})
    end
  end

  defp resolve_gate(conn, id, decision) do
    forge_decision = if decision == :approve, do: "approved", else: "denied"

    case Client.resolve_gate(id, forge_decision, authorization(conn)) do
      :ok ->
        Logger.info(
          "watch decision: #{conn.assigns.current_user.email} #{forge_decision} gate #{id} " <>
            "from device #{conn.assigns.watch_device.id}"
        )

        json(conn, %{
          "id" => id,
          "kind" => "gate",
          "decision" => Atom.to_string(decision),
          "status" => forge_decision,
          "via" => "garmin-watch"
        })

      {:error, :not_configured} ->
        conn
        |> put_status(:not_implemented)
        |> json(%{"error" => "coding-agent service not configured"})

      {:error, {:upstream, 404}} ->
        json(conn, %{
          "id" => id,
          # ── data gathering ────────────────────────────────────────────────────────
          "kind" => "gate",
          "decision" => Atom.to_string(decision),
          "status" => "already_decided",
          "already" => true
        })

      {:error, {:upstream, status}} when status in [401, 403] ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{"error" => "the coding-agent service rejected the request"})

      {:error, error} ->
        Logger.warning("watch gate decision failed: #{inspect(error)}")

        conn
        |> put_status(:bad_gateway)
        |> json(%{"error" => "cannot reach the coding-agent service right now"})
    end
  end

  defp pulse_sections(user, conn) do
    mc = Serializer.mission_control(MissionControl.dashboard(user))
    now_band = mc[:now] || %{}
    active_alerts = mc[:active_alerts] || []

    infra = %{
      "alert_tone" => now_band[:alert_tone],
      "active_alerts" => now_band[:alert_count],
      "drift" => length(now_band[:drift] || []),
      "down" => length(now_band[:down] || []),
      "paused" => length(now_band[:paused] || [])
    }

    case Client.pulse(authorization(conn)) do
      # ── projections ───────────────────────────────────────────────────────────
      {:ok, payload} -> {infra, true, payload, active_alerts}
      {:error, _} -> {infra, false, nil, active_alerts}
    end
  end

  defp gate_cards(conn) do
    case Client.gate_cards(authorization(conn)) do
      {:ok, cards} -> {cards, true}
      {:error, _} -> {[], false}
    end
  end

  defp proposals(user) do
    case AgentActionProposal.visible(%{status: :awaiting_approval}, actor: user) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  defp slim_gate(card, now) do
    run = map(card["run"])
    tool = card["tool"] || "gate"

    %{
      "id" => card["approval_id"],
      "kind" => "gate",
      "title" => tool,
      "project" => run["project_slug"],
      "agent" => run["agent_name"],
      "branch" => run["branch"],
      "requested_at" => card["requested_at"],
      "expires_at" => card["expires_at"],
      "expires_in_seconds" => expires_in(card["expires_at"], now),
      "age_seconds" => age(card["requested_at"], now),
      "risk" => risk_for_gate(tool),
      "watch_action" => gate_watch_action(tool)
    }
  end

  defp gate_detail(card, now) do
    run = map(card["run"])
    tool = card["tool"] || "gate"

    %{
      "id" => card["approval_id"],
      "kind" => "gate",
      "title" => tool,
      "project" => run["project_slug"],
      "agent" => run["agent_name"],
      "branch" => run["branch"],
      "goal" => truncate(run["goal"], 160),
      "actor_email" => run["actor_email"],
      "requested_at" => card["requested_at"],
      "expires_at" => card["expires_at"],
      "expires_in_seconds" => expires_in(card["expires_at"], now),
      "age_seconds" => age(card["requested_at"], now),
      "risk" => risk_for_gate(tool),
      "watch_action" => gate_watch_action(tool),
      "reason_keys" => [],
      "preview_redacted" => true
    }
  end

  defp slim_proposal(proposal, now) do
    %{
      "id" => proposal.id,
      "kind" => "proposal",
      "title" => proposal.tool_name || "action",
      "project" => proposal_project(proposal),
      "agent" => proposal.created_by_email,
      "created_at" => iso(proposal.inserted_at),
      "age_seconds" => age(proposal.inserted_at, now),
      "risk" => to_string(proposal.risk_level),
      "watch_action" => proposal_watch_action(proposal)
    }
  end

  defp compact_pulse(nil, false) do
    %{
      "available" => false,
      "agents_running" => 0,
      "today_ok" => 0,
      "today_failed" => 0,
      "queue" => 0,
      "cost_usd" => nil
    }
  end

  # ── policy ────────────────────────────────────────────────────────────────

  defp compact_pulse(forge, true) do
    runs = get_in(forge, ["today", "runs"]) || %{}
    usage = get_in(forge, ["today", "usage"]) || %{}

    %{
      "available" => true,
      "agents_running" => length(forge["running"] || []),
      "today_ok" => runs["succeeded"] || 0,
      "today_failed" => runs["failed"] || 0,
      "queue" => queue_total(forge["queue"]),
      "cost_usd" => usage["cost_usd"]
    }
  end

  defp queue_total(nil), do: 0

  defp queue_total(queue) when is_map(queue) do
    queue
    |> Map.values()
    |> Enum.filter(&is_number/1)
    |> Enum.sum()
  end

  defp gate_watch_action(tool) when is_binary(tool) do
    if Enum.any?(@phone_only_gate_patterns, &Regex.match?(&1, tool)) do
      # ── decisions plumbing ────────────────────────────────────────────────────
      "phone_only"
    else
      "allow"
    end
  end

  defp gate_watch_action(_), do: "allow"

  defp risk_for_gate(tool) do
    if gate_watch_action(tool) == "phone_only", do: "destructive", else: "guarded"
  end

  defp proposal_watch_action(%AgentActionProposal{risk_level: :destructive}), do: "phone_only"
  defp proposal_watch_action(_), do: "allow"

  defp proposal_project(proposal) do
    args = map(proposal.tool_args)

    args["project"] || args["project_slug"] || args["slug"] || proposal.scope_key
  end

  defp sort_gates(gates) do
    Enum.sort_by(gates, &(&1["expires_in_seconds"] || 999_999))
  end

  defp normalize_decision(value) when value in ["approve", "approved"], do: {:ok, :approve}

  # ── helpers ───────────────────────────────────────────────────────────────

  defp normalize_decision(value) when value in ["reject", "rejected", "deny", "denied"], do: {:ok, :reject}

  defp normalize_decision(_), do: {:error, ~s(decision must be "approve" or "reject")}

  defp normalize_kind(kind, _conn, _id) when kind in ["proposal", "gate"], do: {:ok, kind}

  defp normalize_kind(_kind, conn, id) do
    user = conn.assigns.current_user

    case Ash.get(AgentActionProposal, id, actor: user) do
      {:ok, _proposal} -> {:ok, "proposal"}
      _ -> {:ok, "gate"}
    end
  end

  defp reason_for(:approve, nil), do: {:ok, "looks good"}

  defp reason_for(decision, key) do
    case Map.fetch(@reason_text, key || "") do
      {:ok, text} -> {:ok, text}
      :error when decision == :reject -> {:error, "a preset rejection reason is required"}
      :error -> {:error, "unknown reason_key"}
    end
  end

  defp verb(:approve), do: "approved"
  defp verb(:reject), do: "rejected"

  defp admin_conn(conn, block) do
    if conn.assigns.current_user.platform_role == :admin do
      block.()
    else
      conn
      |> put_status(:forbidden)
      |> json(%{"error" => "watch data is admin-only"})
    end
  end

  defp not_found(conn, message) do
    conn |> put_status(:not_found) |> json(%{"error" => message})
  end

  defp device_label(conn) do
    case conn.assigns[:watch_device] do
      %{label: label} when is_binary(label) and label != "" -> label
      _ -> "Garmin watch"
    end
  end

  defp authorization(conn) do
    case get_req_header(conn, "authorization") do
      [value | _] -> value
      [] -> nil
    end
  end

  defp expires_in(nil, _now), do: nil

  defp expires_in(value, now) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> max(DateTime.diff(at, now, :second), 0)
      _ -> nil
    end
  end

  defp age(nil, _now), do: nil
  defp age(%DateTime{} = at, now), do: max(DateTime.diff(now, at, :second), 0)

  defp age(value, now) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> max(DateTime.diff(now, at, :second), 0)
      _ -> nil
    end
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp truncate(nil, _max), do: nil

  defp truncate(text, max) when is_binary(text) do
    if String.length(text) > max do
      String.slice(text, 0, max) <> "…"
    else
      text
    end
  end

  defp map(value) when is_map(value), do: value
  defp map(_), do: %{}

  defp agents_list(nil), do: []

  defp agents_list(forge) when is_map(forge) do
    Enum.map(forge["running"] || [], fn run ->
      %{
        "run_id" => run["run_id"],
        "goal" => truncate(run["goal"], 80),
        "project" => run["project_slug"],
        "agent" => run["agent_name"],
        "branch" => run["branch"],
        "started_at" => run["started_at"]
      }
    end)
  end

  defp slim_alert(nil), do: nil

  defp slim_alert(a) when is_map(a) do
    get = fn key ->
      Map.get(a, key) || Map.get(a, Atom.to_string(key))
    end

    %{
      "id" => get.(:id),
      "alert_type" => get.(:alert_type),
      "severity" => get.(:severity),
      "service_name" => get.(:service_name),
      "message" => truncate(get.(:message), 80),
      "fired_at" => get.(:fired_at) || get.(:inserted_at)
    }
  end
end

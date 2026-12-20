defmodule OpsCenterWeb.Api.V1.ApprovalsController do
  @moduledoc """
  B-2291: the phone's approvals surface — one endpoint over BOTH approval
  systems:

    * **ActionProposals** (native, durable): agent-authored actions waiting
      on a human, approved/rejected here through the resource's own actions —
      policy, the mandatory non-blank reason, and the `approved_by_email`
      stamp are the resource's; this controller only carries them.
    * **Forge gate cards** (ephemeral): an agent run blocked mid-tool-call on
      the harness, proxied to forge.example.org with the *caller's own
      credential* forwarded as `X-OpsCenter-Key`, so the forge resolves the
      real actor and records their email on its event stream. Best-effort:
      the forge being down hides this section, never the proposals.

  Admin-only throughout (`403` otherwise): approvals decide what agents do
  to real repos. Approving does NOT dispatch — the sync executor is a
  long-running call, wrong shape for a phone; dispatch follows its existing
  paths.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Agent.MobilePush
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Integrations.CodingAgent, as: Client
  alias OpsCenter.Maintenance.IncidentLink
  alias OpsCenter.Notifications.Audience

  require Logger

  def index(conn, _params) do
    admin_conn(conn, fn ->
      {:ok, proposals} =
        AgentActionProposal.visible(%{status: :awaiting_approval},
          actor: conn.assigns.current_user
        )

      {gate_cards, recent, available} =
        with {:ok, cards} <- Client.gate_cards(authorization(conn)),
             {:ok, rows} <- Client.gate_history(authorization(conn)) do
          {cards, rows, true}
        else
          _ -> {[], [], false}
        end

      json(conn, %{
        "proposals" => Enum.map(proposals, &proposal_body/1),
        "gate_cards" => gate_cards,
        "recent" => recent,
        "gate_cards_available" => available
      })
    end)
  end

  def approve_proposal(conn, %{"id" => id} = params) do
    decide(conn, id, :approve, params["approval_reason"])
  end

  def reject_proposal(conn, %{"id" => id} = params) do
    decide(conn, id, :reject, params["approval_reason"])
  end

  def resolve_gate(conn, %{"id" => id} = params) do
    admin_conn(conn, fn ->
      decision = params["decision"]

      if decision in ["approved", "denied"] do
        case Client.resolve_gate(
               id,
               decision,
               authorization(conn),
               to_string(conn.assigns.current_user.email)
             ) do
          :ok ->
            json(conn, %{
              "approval_id" => id,
              "decision" => decision,
              "actor" => conn.assigns.current_user.email
            })

          {:error, :not_configured} ->
            conn
            |> put_status(:not_implemented)
            |> json(%{"error" => "coding-agent service not configured"})

          {:error, {:upstream, 404}} ->
            conn
            |> put_status(:not_found)
            |> json(%{
              "error" => "no pending gate card with that id (already resolved, or timed out)"
            })

          {:error, {:upstream, status}} when status in [401, 403] ->
            conn
            |> put_status(:bad_gateway)
            |> json(%{"error" => "the coding-agent service rejected the request"})

          {:error, _} ->
            conn
            |> put_status(:bad_gateway)
            |> json(%{"error" => "cannot reach the coding-agent service right now"})
        end
      else
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{"error" => ~s(decision must be "approved" or "denied")})
      end
    end)
  end

  @doc """
  The forge calls this when a gate card starts waiting (B-2291): a push ping
  to admin devices. Admin bearer only — the forge's daemon credential is an
  admin principal; the human's identity attaches later, at decision time.
  """
  def notify(conn, %{"title" => title, "body" => body} = params) when is_binary(title) and is_binary(body) do
    admin_conn(conn, fn ->
      MobilePush.notify_approval(
        String.slice(title, 0, 80),
        String.slice(body, 0, 200),
        %{"session_id" => params["session_id"]}
      )

      # B-3024: a new forge gate card is an approvals invalidation. Gate cards
      # carry no project, so only admins are in the audience.
      Audience.broadcast_approval(nil,
        session_id: params["session_id"],
        reason: :created
      )

      # B-3263: the same notification is an approval observation for any
      # campaign registered with this forge session. Best-effort; an unknown
      # session is skipped and the phone response is unchanged.
      OpsCenter.Campaigns.Approvals.ingest_notify(params)

      json(conn, %{"ok" => true})
    end)
  end

  def notify(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => "title and body are required"})
  end

  # Approve/reject a proposal through the resource's own action: policy
  # (`approvable_proposal?`), the mandatory reason, and the approved_by
  # stamping all live there. This controller maps the failures to HTTP.
  defp decide(conn, id, action, reason) do
    admin_conn(conn, fn ->
      user = conn.assigns.current_user

      with {:ok, proposal} <- fetch_proposal(id, user),
           :ok <- reason_present?(reason) do
        case Ash.update(proposal, %{approval_reason: reason}, action: action, actor: user) do
          {:ok, updated} ->
            json(conn, proposal_body(updated))

          {:error, error} ->
            Logger.warning("approvals #{action} by #{user.email} on #{id} failed: #{inspect(error)}")

            conn
            |> put_status(:unprocessable_entity)
            |> json(%{"error" => "the proposal is not in an approvable state under policy"})
        end
      else
        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{"error" => "no such proposal (or not visible to you)"})

        {:error, :reason_required} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{"error" => "approval_reason is required"})
      end
    end)
  end

  defp fetch_proposal(id, user) do
    case Ash.get(AgentActionProposal, id, actor: user) do
      {:ok, proposal} -> {:ok, proposal}
      {:error, _} -> {:error, :not_found}
    end
  end

  defp reason_present?(reason) when is_binary(reason) do
    if String.trim(reason) == "", do: {:error, :reason_required}, else: :ok
  end

  defp reason_present?(_), do: {:error, :reason_required}

  # Admin-only gate for every approvals operation.
  defp admin_conn(conn, block) do
    if conn.assigns.current_user.platform_role == :admin do
      block.()
    else
      conn
      |> put_status(:forbidden)
      |> json(%{"error" => "approvals are admin-only"})
    end
  end

  defp authorization(conn) do
    case get_req_header(conn, "authorization") do
      [value | _] -> value
      [] -> nil
    end
  end

  defp proposal_body(p) do
    %{
      "id" => p.id,
      "tool_name" => p.tool_name,
      "diagnosis" => p.diagnosis,
      "proposed_action" => p.proposed_action,
      "risk_level" => to_string(p.risk_level),
      "status" => to_string(p.status),
      "trigger_type" => p.trigger_type,
      "trigger_id" => p.trigger_id,
      "created_by_email" => p.created_by_email,
      "created_at" => iso(p.inserted_at),
      "approved_by_email" => p.approved_by_email,
      "approval_reason" => p.approval_reason,
      # B-2556: for an incident restart, what the linked situation is rooted at
      # (host vs project), so the approver can judge whether a host unit
      # restart can be the fix. nil for every other proposal.
      "incident" => IncidentLink.context(p.tool_name, p.tool_args)
    }
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end

defmodule OpsCenterWeb.Api.TicketingWebhookController do
  @moduledoc """
  Inbound ticketing webhooks (B-4730): GitHub Issues + Jira.

  GitHub: HMAC-SHA256 over the raw body (`x-hub-signature-256`),
  secret from `config :ops_center, :ticketing_webhook_secret`
  (env `TICKET_WEBHOOK_SECRET`). Jira has no signing: shared-token
  check against `config :ops_center, :ticketing_webhook_token`
  (env `TICKET_WEBHOOK_TOKEN`) via `?token=` query param or the
  `x-opscenter-ticketing-token` header — put the token in the webhook
  URL you register in Jira.

  Both funnel into `Ticketing.Sync.apply_inbound/1`: title/body/
  provider_status refresh only, never an internal status flip.
  Unmatched external keys are acknowledged-and-ignored (an issue
  created directly in GitHub/Jira that OpsCenter never filed is not
  an error — filing it locally is an operator/agent decision).
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Ticketing.Providers.GitHub
  alias OpsCenter.Ticketing.Providers.Jira
  alias OpsCenter.Ticketing.Sync

  require Logger

  def github(conn, params) do
    if verify_github(conn) do
      event = conn |> get_req_header("x-github-event") |> List.first()
      dispatch(conn, GitHub.parse_webhook(event, params))
    else
      reject(conn, "github signature")
    end
  end

  def jira(conn, params) do
    if verify_jira_token(conn) do
      event = params["webhookEvent"]
      dispatch(conn, Jira.parse_webhook(event, params))
    else
      reject(conn, "jira token")
    end
  end

  defp dispatch(conn, {:ok, inbound}) do
    case Sync.apply_inbound(inbound) do
      :ok ->
        json(conn, %{status: "applied", external_key: inbound.external_key})

      :ignore ->
        json(conn, %{status: "ignored", reason: "no matching ticket"})

      {:error, reason} ->
        json(conn, %{status: "error", reason: reason |> inspect() |> String.slice(0, 200)})
    end
  end

  defp dispatch(conn, :ignore), do: json(conn, %{status: "ignored"})

  defp reject(conn, what) do
    Logger.warning("TicketingWebhook: rejected #{what}")
    conn |> put_status(:unauthorized) |> json(%{error: "unauthorized"})
  end

  defp verify_github(conn) do
    secret = Application.get_env(:ops_center, :ticketing_webhook_secret)
    raw_body = conn.private[:raw_body] || ""

    with secret when is_binary(secret) and secret != "" <- secret,
         [signature] <- get_req_header(conn, "x-hub-signature-256") do
      expected =
        "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, raw_body), case: :lower)

      Plug.Crypto.secure_compare(expected, signature)
    else
      _ -> false
    end
  end

  defp verify_jira_token(conn) do
    token = Application.get_env(:ops_center, :ticketing_webhook_token)

    # B-4848: prefer the header. Jira Cloud webhooks cannot send custom
    # headers, so `?token=` stays accepted; it is masked in Phoenix's param
    # logs, but a proxy access log in front of OpsCenter may still record it.
    given =
      conn |> get_req_header("x-opscenter-ticketing-token") |> List.first() ||
        conn.params["token"]

    is_binary(token) and token != "" and is_binary(given) and
      Plug.Crypto.secure_compare(token, given)
  end
end

defmodule OpsCenter.Startup.OauthClients do
  @moduledoc """
  Registers the *static* OAuth 2.1 clients listed in config, at boot.

  B-1266 registration is static by decision and has so far meant
  `mix ops_center.oauth.register_client` — which has no equivalent on a
  deployed node: production ships no mix, so client registration must not
  depend on it. Instead the list of clients is *configuration*, and every
  boot reconciles config into `oauth_clients`:

      # config/runtime.exs — one entry per fleet client
      config :ops_center, :oauth_static_clients, [
        %{
          client_name: "ops_center_mobile",
          redirect_uris: ["opscentermobile://oauth/callback"],
          scope: "api"
        }
      ]

  An add-on mounted under ops center's own origin (`/agents`) adds
  `skip_consent: true`, so its users sign in without a consent screen
  (B-5092, `OpsCenterWeb.Plugs.FirstPartyConsent`).

  Reconciling is idempotent and goes through the same actions the mix task
  uses: `create :register` when the name has no row yet, `:update_redirects`
  when it does (so a re-typed redirect URI fixes itself on the next boot).
  The `client_id` is the row's UUID — non-secret by design, printed on first
  registration — and the client wires it into its own config, exactly as the
  mix task's output instructs.

  With no (or empty) config this is a plain no-op: dev can keep using the
  mix task. Placement is immediately after `MigrationRunner` (the table has
  to exist) and the child is `restart: :transient`, the same bounded-retry
  shape as MonitorBootstrap (B-1466):

    * a skipped bad entry (logged) is not a failure and does not retry;
    * a *systemic* failure — the table unreachable, a peer's migration still
      open — surfaces as an exception, which crashes this child and hands
      the retry to the supervisor (bounded by the tree's max_restarts).
      Reconcile itself therefore always returns `:ok`: `{:error, _}` would
      be a dead clause, as the OTP type checker demonstrated on first
      build (2026-10-21).

  Redirect URIs are further validated by the authorization endpoint — a
  typo surfaces at sign-in time for that client, not as a node that is
  down.
  """

  use GenServer, restart: :transient

  alias OpsCenter.Accounts.OauthClient

  require Ash.Query
  require Logger

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    send(self(), :reconcile)
    {:ok, :reconciling}
  end

  @impl true
  def handle_info(:reconcile, state) do
    # A bad entry is logged and skipped inside reconcile; a systemic failure
    # raises, crashing the transient child so the supervisor retries it. So
    # when reconcile returns, the only possible value is :ok.
    :ok = reconcile()

    Logger.info("OauthClients: static client config reconciled")
    {:stop, :normal, state}
  end

  @doc """
  Reconcile every configured client into `oauth_clients`.

  Always `:ok`: a malformed entry is logged and skipped inside, and a
  systemic failure (the table unreachable) raises rather than returning —
  the transient child crash is the retry. See the moduledoc.
  """
  def reconcile do
    case Application.get_env(:ops_center, :oauth_static_clients, []) do
      [] ->
        :ok

      entries when is_list(entries) ->
        Enum.each(entries, &reconcile_client/1)
        :ok
    end
  end

  defp reconcile_client(client) do
    case normalize(client) do
      {:ok, name, redirect_uris, scope, skip_consent} ->
        attrs = %{
          client_name: name,
          redirect_uris: redirect_uris,
          grant_types: ["authorization_code", "refresh_token"],
          response_types: ["code"],
          token_endpoint_auth_method: "none",
          scope: scope,
          skip_consent: skip_consent
        }

        case OauthClient
             |> Ash.Query.filter(client_name: name)
             |> Ash.read_one(authorize?: false) do
          {:ok, nil} ->
            row =
              OauthClient
              |> Ash.Changeset.for_create(:register, attrs)
              |> Ash.create!(authorize?: false)

            Logger.info(
              "OauthClients: registered #{name} with client_id #{row.id} " <>
                "(redirects: #{Enum.join(redirect_uris, ", ")}, scope: #{scope})"
            )

            :ok

          {:ok, existing} ->
            existing =
              existing
              |> Ash.Changeset.for_update(:update_redirects, %{redirect_uris: redirect_uris})
              |> Ash.update!(authorize?: false)

            # B-5092: config is the source of truth for the consent skip.
            if existing.skip_consent != skip_consent do
              existing
              |> Ash.Changeset.for_update(:set_skip_consent, %{skip_consent: skip_consent})
              |> Ash.update!(authorize?: false)

              Logger.info("OauthClients: #{name} skip_consent is now #{skip_consent}")
            end

            Logger.info("OauthClients: refreshed redirects for #{name} (client_id #{existing.id})")

            :ok

          {:error, error} ->
            Logger.error("OauthClients: could not look up #{name}: #{Exception.message(error)} — skipped")

            :ok
        end

      {:error, reason} ->
        Logger.error("OauthClients: invalid static client entry #{inspect(client)}: #{reason} — skipped")

        :ok
    end
  end

  defp normalize(%{client_name: name, redirect_uris: redirect_uris} = client)
       when is_binary(name) and name != "" and is_list(redirect_uris) do
    uris = Enum.filter(redirect_uris, &is_binary/1)
    scope = Map.get(client, :scope, "api")

    cond do
      uris == [] ->
        {:error, "redirect_uris must be a non-empty list of strings"}

      not is_binary(scope) ->
        {:error, "scope must be a string"}

      true ->
        # B-5092: only a literal true skips consent.
        {:ok, name, uris, scope, Map.get(client, :skip_consent) == true}
    end
  end

  defp normalize(_), do: {:error, "expected a map with client_name and redirect_uris"}
end

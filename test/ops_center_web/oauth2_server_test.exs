defmodule OpsCenterWeb.Oauth2ServerTest do
  @moduledoc """
  B-1265: end-to-end OAuth 2.1 authorization-code + PKCE flow against the
  mounted `OpsCenter.Oauth2Server`, and proof that the minted access token
  authenticates `/api/v1` exactly like a personal api-key (the seam the harness
  `OpsCenter.Client.resolve/1` consumes unchanged).
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.OauthClient

  require Ash.Query

  @redirect_uri "https://forge.example.org/auth/ops_center/callback"

  defp register_client!(attrs \\ %{}) do
    defaults = %{
      client_name: "coding_agent",
      redirect_uris: [@redirect_uri],
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      token_endpoint_auth_method: "none",
      scope: "api"
    }

    OauthClient
    |> Ash.Changeset.for_create(:register, Map.merge(defaults, Map.new(attrs)))
    |> Ash.create!(authorize?: false)
  end

  defp pkce do
    verifier = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    {verifier, challenge}
  end

  defp authorize_params(client, challenge, extra \\ %{}) do
    Map.merge(
      %{
        "response_type" => "code",
        "client_id" => client.id,
        "redirect_uri" => @redirect_uri,
        "scope" => "api",
        "state" => "test-state-123",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "resource" => "http://localhost:4002/api/v1"
      },
      extra
    )
  end

  defp exchange_code!(conn, client, code, verifier) do
    post(conn, "/oauth/token", %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => @redirect_uri,
      "client_id" => client.id,
      "code_verifier" => verifier
    })
  end

  defp scrape_consent_form(body) do
    %{
      "consent_request" => scrape_hidden(body, "consent_request"),
      "_csrf_token" => scrape_hidden(body, "_csrf_token")
    }
  end

  defp scrape_hidden(body, name) do
    case Regex.run(~r/name="#{name}" value="([^"]+)"/, body) do
      [_, value] -> value
      _ -> flunk("hidden input #{name} not found in consent form")
    end
  end

  describe "discovery + registration posture" do
    test "discovery document advertises the issuer and PKCE-only flow", %{conn: conn} do
      conn = get(conn, "/.well-known/oauth-authorization-server")
      body = json_response(conn, 200)

      assert body["issuer"] == "http://localhost:4002"
      assert body["authorization_endpoint"] =~ "/oauth/authorize"
      assert body["token_endpoint"] =~ "/oauth/token"
      assert body["code_challenge_methods_supported"] == ["S256"]
      # Static registration only (Decision 9): no registration_endpoint.
      refute Map.has_key?(body, "registration_endpoint")
    end

    test "POST /oauth/register is off (DCR disabled)", %{conn: conn} do
      conn = post(conn, "/oauth/register", %{"client_name" => "rogue"})
      assert conn.status == 404
    end
  end

  describe "authorization-code + PKCE flow" do
    setup do
      user = OpsCenter.Factory.create!(:user)
      client = register_client!()
      {:ok, user: user, client: client}
    end

    test "unauthenticated authorize redirects to sign-in", %{conn: conn, client: client} do
      {_v, challenge} = pkce()
      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))

      assert conn.status == 302
      assert redirected_to(conn) =~ "/sign-in"
    end

    test "consent → code → token → /api/v1/me", %{conn: conn, user: user, client: client} do
      {verifier, challenge} = pkce()
      conn = log_in_user(conn, user)

      # 1. First authorize renders the consent screen (no recorded consent).
      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))
      assert html_response(conn, 200) =~ "coding_agent"

      form = scrape_consent_form(conn.resp_body)

      assert is_binary(form["consent_request"])

      # 2. Approving records consent and redirects with a code.
      conn =
        post(conn, "/oauth/authorize", Map.put(form, "action", "approve"))

      assert conn.status == 302
      location = redirected_to(conn)
      assert location =~ @redirect_uri
      uri = URI.parse(location)
      query = URI.decode_query(uri.query)
      assert query["state"] == "test-state-123"
      assert is_binary(query["code"])

      # 3. Code exchange with the PKCE verifier mints the token pair.
      conn = exchange_code!(conn, client, query["code"], verifier)
      token = json_response(conn, 200)
      assert token["token_type"] == "Bearer"
      assert is_binary(token["access_token"])
      assert is_binary(token["refresh_token"])

      # 4. The access token authenticates /api/v1/me exactly like an api-key.
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token["access_token"]}")
        |> get("/api/v1/me")

      me = json_response(conn, 200)
      assert me["email"] == to_string(user.email)
    end

    test "a second authorize skips the consent screen once consent is recorded", %{
      conn: conn,
      user: user,
      client: client
    } do
      {_v, challenge} = pkce()
      conn = log_in_user(conn, user)

      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))
      form = scrape_consent_form(conn.resp_body)

      post(conn, "/oauth/authorize", Map.put(form, "action", "approve"))

      conn =
        build_conn()
        |> log_in_user(user)
        |> get(
          "/oauth/authorize",
          authorize_params(client, challenge)
        )

      assert conn.status == 302
      assert redirected_to(conn) =~ "code="
    end

    test "denied consent redirects with access_denied and no code", %{
      conn: conn,
      user: user,
      client: client
    } do
      {_v, challenge} = pkce()
      conn = log_in_user(conn, user)

      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))
      form = scrape_consent_form(conn.resp_body)

      conn =
        post(conn, "/oauth/authorize", Map.put(form, "action", "deny"))

      assert conn.status == 302
      query = conn |> redirected_to() |> URI.parse() |> Map.get(:query) |> URI.decode_query()
      assert query["error"] == "access_denied"
      refute query["code"]
    end

    test "code exchange fails with a wrong PKCE verifier", %{
      conn: conn,
      user: user,
      client: client
    } do
      {_verifier, challenge} = pkce()
      conn = log_in_user(conn, user)

      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))
      form = scrape_consent_form(conn.resp_body)

      conn =
        post(conn, "/oauth/authorize", Map.put(form, "action", "approve"))

      code =
        conn
        |> redirected_to()
        |> URI.parse()
        |> Map.get(:query)
        |> URI.decode_query()
        |> Map.get("code")

      {wrong_verifier, _} = pkce()
      conn = exchange_code!(conn, client, code, wrong_verifier)
      body = json_response(conn, 400)
      assert body["error"] == "invalid_grant"
    end

    test "authorize with a mismatched resource parameter is refused", %{
      conn: conn,
      user: user,
      client: client
    } do
      {_v, challenge} = pkce()
      conn = log_in_user(conn, user)

      conn =
        get(
          conn,
          "/oauth/authorize",
          authorize_params(client, challenge, %{"resource" => "https://evil.example.com/api"})
        )

      # The server must not mint a code for an audience it doesn't own.
      assert conn.status in [400, 302]

      if conn.status == 302 do
        query = conn |> redirected_to() |> URI.parse() |> Map.get(:query)
        if query, do: assert(URI.decode_query(query)["error"]), else: :ok
      end
    end

    test "an unregistered client_id is refused", %{conn: conn, user: user} do
      {_v, challenge} = pkce()
      conn = log_in_user(conn, user)

      ghost = %{id: Ash.UUIDv7.generate()}

      conn = get(conn, "/oauth/authorize", authorize_params(ghost, challenge))
      # Error surface is either a 400 or a redirect carrying the error —
      # never a code.
      refute conn.status == 200

      if conn.status == 302 do
        query = conn |> redirected_to() |> URI.parse() |> Map.get(:query)
        if query, do: refute(URI.decode_query(query)["code"]), else: :ok
      end
    end
  end

  describe "refresh-token rotation" do
    test "refreshing rotates the token and the old one is rejected on reuse", %{conn: conn} do
      user = OpsCenter.Factory.create!(:user)
      client = register_client!()
      {verifier, challenge} = pkce()
      conn = log_in_user(conn, user)

      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))
      form = scrape_consent_form(conn.resp_body)

      conn =
        post(conn, "/oauth/authorize", Map.put(form, "action", "approve"))

      code =
        conn
        |> redirected_to()
        |> URI.parse()
        |> Map.get(:query)
        |> URI.decode_query()
        |> Map.get("code")

      conn = exchange_code!(conn, client, code, verifier)
      %{"refresh_token" => refresh} = json_response(conn, 200)

      conn =
        post(build_conn(), "/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => refresh,
          "client_id" => client.id
        })

      rotated = json_response(conn, 200)
      assert is_binary(rotated["access_token"])
      assert rotated["refresh_token"] != refresh

      # Reuse of the rotated-out refresh token is detected and rejected.
      conn =
        post(build_conn(), "/oauth/token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => refresh,
          "client_id" => client.id
        })

      assert json_response(conn, 400)["error"] in ["invalid_grant", "invalid_request"]
    end
  end

  describe "first-party clients skip the consent screen (B-5092)" do
    setup do
      user = OpsCenter.Factory.create!(:user)
      {:ok, user: user}
    end

    defp consents(user) do
      OpsCenter.Accounts.OauthConsent
      |> Ash.Query.filter(user_id == ^user.id)
      |> Ash.read!(authorize?: false)
    end

    test "a skip_consent client gets its code with no consent page", %{conn: conn, user: user} do
      client = register_client!(%{client_name: "agents", skip_consent: true})
      {verifier, challenge} = pkce()

      conn =
        conn |> log_in_user(user) |> get("/oauth/authorize", authorize_params(client, challenge))

      assert conn.status == 302
      query = conn |> redirected_to() |> URI.parse() |> Map.get(:query) |> URI.decode_query()
      assert query["state"] == "test-state-123"
      assert is_binary(query["code"])
      assert [%{client_id: client_id, scope: "api"}] = consents(user)
      assert client_id == client.id

      conn = exchange_code!(build_conn(), client, query["code"], verifier)
      assert is_binary(json_response(conn, 200)["access_token"])
    end

    test "a client without the flag still shows the consent page", %{conn: conn, user: user} do
      client = register_client!()
      {_v, challenge} = pkce()

      conn =
        conn |> log_in_user(user) |> get("/oauth/authorize", authorize_params(client, challenge))

      assert html_response(conn, 200) =~ "consent_request"
      assert consents(user) == []
    end

    test "an invalid request on a skip_consent client grants nothing", %{conn: conn, user: user} do
      client = register_client!(%{client_name: "agents", skip_consent: true})
      {_v, challenge} = pkce()

      bad_redirect =
        conn
        |> log_in_user(user)
        |> get(
          "/oauth/authorize",
          authorize_params(client, challenge, %{"redirect_uri" => "https://evil.example/cb"})
        )

      refute bad_redirect.status == 302 and redirected_to(bad_redirect) =~ "code="

      bad_scope =
        build_conn()
        |> log_in_user(user)
        |> get("/oauth/authorize", authorize_params(client, challenge, %{"scope" => "api admin"}))

      refute bad_scope.status == 302 and redirected_to(bad_scope) =~ "code="

      no_pkce =
        build_conn()
        |> log_in_user(user)
        |> get(
          "/oauth/authorize",
          Map.delete(authorize_params(client, challenge), "code_challenge")
        )

      refute no_pkce.status == 302 and redirected_to(no_pkce) =~ "code="
      assert consents(user) == []
    end

    test "without a session it is the sign-in redirect, nothing granted", %{
      conn: conn,
      user: user
    } do
      client = register_client!(%{client_name: "agents", skip_consent: true})
      {_v, challenge} = pkce()

      conn = get(conn, "/oauth/authorize", authorize_params(client, challenge))

      assert redirected_to(conn) =~ "/sign-in"
      assert consents(user) == []
    end

    test "a POST to the consent endpoint is not affected", %{conn: conn, user: user} do
      client = register_client!(%{client_name: "agents", skip_consent: true})
      {_v, challenge} = pkce()

      conn =
        conn
        |> log_in_user(user)
        |> post(
          "/oauth/authorize",
          Map.put(authorize_params(client, challenge), "action", "approve")
        )

      assert conn.status == 400
      assert consents(user) == []
    end
  end
end

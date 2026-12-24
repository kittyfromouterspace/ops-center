defmodule OpsCenter.Infrastructure.GitHubTokenTest do
  @moduledoc """
  B-5293: the one place OpsCenter gets a GitHub token from.

  App mode mints a one-hour installation token from the GitHub App's private
  key (no person behind it); OAuth mode is the stored user token, as before.
  A token GitHub refuses is dropped from the cache and raised as an alert,
  never logged.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubToken
  alias OpsCenter.Monitoring.Rules.GithubTokenRejected

  @stub __MODULE__.GitHub

  setup do
    previous_http = Application.fetch_env(:ops_center, :github_http_opts)
    previous_report = Application.fetch_env(:ops_center, :github_token_report)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)

    test_pid = self()
    Application.put_env(:ops_center, :github_token_report, &send(test_pid, {:findings, &1}))
    GitHubToken.reset_cache()

    on_exit(fn ->
      restore(:github_http_opts, previous_http)
      restore(:github_token_report, previous_report)
      GitHubToken.reset_cache()
    end)

    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    public = {:RSAPublicKey, elem(key, 2), elem(key, 3)}

    {:ok, pem: pem, public: public}
  end

  defp restore(k, {:ok, v}), do: Application.put_env(:ops_center, k, v)
  defp restore(k, :error), do: Application.delete_env(:ops_center, k)

  defp put!(key, value), do: :ok = Secret.set_secret("github", key, value, "test", authorize?: false)

  defp app!(pem) do
    put!("app_id", "4242")
    put!("app_private_key", pem)
    put!("app_installation_id", "777")
  end

  defp expires_in(seconds), do: DateTime.utc_now() |> DateTime.shift(second: seconds) |> DateTime.to_iso8601()

  # mint: {status, token, expires_at}; records every request
  defp stub_github(opts) do
    test_pid = self()
    {:ok, n} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(@stub, fn conn ->
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      send(test_pid, {:request, conn.method, conn.request_path, auth})

      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/777/access_tokens"} ->
          i = Agent.get_and_update(n, &{&1 + 1, &1 + 1})
          {status, ttl} = Keyword.get(opts, :mint, {201, 3600})

          if status == 201,
            do:
              conn
              |> Plug.Conn.put_status(201)
              |> Req.Test.json(%{"token" => "ghs_minted_#{i}", "expires_at" => expires_in(ttl)}),
            else: conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"message" => "nope"})

        {"GET", "/installation/repositories"} ->
          status = Keyword.get(opts, :check, 200)

          conn
          |> Plug.Conn.put_status(status)
          |> Req.Test.json(%{"total_count" => 3, "repositories" => []})

        {"GET", "/user"} ->
          status = Keyword.get(opts, :check, 200)
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"login" => "octo"})
      end
    end)
  end

  describe "mode and get" do
    test "nothing stored: not connected" do
      assert GitHubToken.mode() == :none
      assert GitHubToken.get() == {:error, :not_connected}
    end

    test "only the OAuth token: oauth mode returns it, no request" do
      stub_github([])
      put!("access_token", "gho_user")
      assert GitHubToken.mode() == :oauth
      assert GitHubToken.get() == {:ok, "gho_user"}
      refute_received {:request, _, _, _}
    end

    test "an incomplete app setup is not app mode", %{pem: pem} do
      put!("app_id", "4242")
      put!("app_private_key", pem)
      assert GitHubToken.mode() == :none
    end

    test "app mode mints an installation token with a signed JWT", %{pem: pem, public: public} do
      stub_github([])
      app!(pem)
      put!("access_token", "gho_user")

      assert GitHubToken.mode() == :app
      assert {:ok, "ghs_minted_1"} = GitHubToken.get()

      assert_received {:request, "POST", "/app/installations/777/access_tokens", "Bearer " <> jwt}
      [h, c, s] = String.split(jwt, ".")

      assert %{"alg" => "RS256", "typ" => "JWT"} =
               h |> Base.url_decode64!(padding: false) |> Jason.decode!()

      claims = c |> Base.url_decode64!(padding: false) |> Jason.decode!()
      now = System.system_time(:second)
      assert claims["iss"] == 4242
      assert claims["iat"] <= now - 30
      assert claims["exp"] > now and claims["exp"] <= now + 600

      assert :public_key.verify(
               h <> "." <> c,
               :sha256,
               Base.url_decode64!(s, padding: false),
               public
             )
    end

    test "the minted token is cached until shortly before it expires", %{pem: pem} do
      stub_github(mint: {201, 3600})
      app!(pem)
      assert {:ok, "ghs_minted_1"} = GitHubToken.get()
      assert {:ok, "ghs_minted_1"} = GitHubToken.get()
    end

    test "a token close to expiry is minted again", %{pem: pem} do
      stub_github(mint: {201, 120})
      app!(pem)
      assert {:ok, "ghs_minted_1"} = GitHubToken.get()
      assert {:ok, "ghs_minted_2"} = GitHubToken.get()
    end

    test "changing the app credentials drops the cached token", %{pem: pem} do
      stub_github([])
      app!(pem)
      assert {:ok, "ghs_minted_1"} = GitHubToken.get()
      put!("app_id", "4243")
      assert {:ok, "ghs_minted_2"} = GitHubToken.get()
    end

    test "a failed mint raises the alert and falls back to the OAuth token", %{pem: pem} do
      stub_github(mint: {401, 0})
      app!(pem)
      put!("access_token", "gho_user")

      log = capture_log(fn -> assert GitHubToken.get() == {:ok, "gho_user"} end)

      assert_received {:findings, [finding]}
      assert finding.rule_module == GithubTokenRejected
      assert finding.metadata["source"] == "token_mint"
      assert finding.metadata["mode"] == "app"
      refute log =~ "BEGIN RSA"
      refute inspect(finding) =~ "BEGIN RSA"
    end

    test "a failed mint without an OAuth token is an error", %{pem: pem} do
      stub_github(mint: {404, 0})
      app!(pem)
      capture_log(fn -> assert {:error, {:mint_failed, {:http, 404}}} = GitHubToken.get() end)
      assert_received {:findings, [_]}
    end
  end

  describe "rejected/2" do
    test "drops the cached token and raises the alert without the token", %{pem: pem} do
      stub_github([])
      app!(pem)
      assert {:ok, "ghs_minted_1"} = GitHubToken.get()

      capture_log(fn -> GitHubToken.rejected(:head_poller, 401) end)

      assert_received {:findings, [finding]}
      assert finding.scope_key == "github/access_token"
      assert finding.metadata == %{"status" => 401, "source" => "head_poller", "mode" => "app"}
      refute inspect(finding) =~ "ghs_minted"

      assert {:ok, "ghs_minted_2"} = GitHubToken.get()
    end

    test "oauth mode names its mode" do
      put!("access_token", "gho_user")
      capture_log(fn -> GitHubToken.rejected(:provisioner, 401) end)
      assert_received {:findings, [%{metadata: %{"mode" => "oauth", "source" => "provisioner"}}]}
    end
  end

  describe "status/0" do
    test "not connected" do
      assert GitHubToken.status() == %{mode: :none, ok?: nil}
    end

    test "app mode: checked against the installation, cached", %{pem: pem} do
      stub_github([])
      app!(pem)
      assert %{mode: :app, ok?: true} = GitHubToken.status()
      assert_received {:request, "GET", "/installation/repositories", "Bearer ghs_minted_1"}
      assert %{mode: :app, ok?: true} = GitHubToken.status()
      refute_received {:request, "GET", "/installation/repositories", _}
    end

    test "oauth mode: a refused token reports it and raises the alert" do
      stub_github(check: 401)
      put!("access_token", "gho_user")
      capture_log(fn -> assert %{mode: :oauth, ok?: false} = GitHubToken.status() end)
      assert_received {:request, "GET", "/user", "Bearer gho_user"}
      assert_received {:findings, [%{metadata: %{"source" => "settings"}}]}
    end
  end
end

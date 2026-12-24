defmodule OpsCenterWeb.Api.GitHubTokenControllerTest do
  @moduledoc """
  B-54: `POST /api/internal/github-token` hands the Agents add-on a GitHub
  token for one repository and the permissions it asks for, minted from
  OpsCenter's own App. Only a `:github_token_minter` grant may ask; the
  shared bearer every tenant VM holds never can. The log names who asked,
  the repo and the permissions, never the token.
  """
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubToken

  require Logger

  @shared "test-internal-token"
  @stub __MODULE__.GitHub
  @path "/api/internal/github-token"
  @body %{"repo" => "acme/widgets", "permissions" => %{"statuses" => "write"}}

  setup do
    prev_token = Application.get_env(:ops_center, :internal_api_token)
    prev_http = Application.fetch_env(:ops_center, :github_http_opts)
    Application.put_env(:ops_center, :internal_api_token, @shared)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)
    GitHubToken.reset_cache()

    on_exit(fn ->
      if is_nil(prev_token),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev_token)

      case prev_http do
        {:ok, v} -> Application.put_env(:ops_center, :github_http_opts, v)
        :error -> Application.delete_env(:ops_center, :github_http_opts)
      end

      GitHubToken.reset_cache()
    end)

    Req.Test.stub(@stub, fn conn ->
      at = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()

      conn
      |> Plug.Conn.put_status(201)
      |> Req.Test.json(%{"token" => "ghs_secret_value", "expires_at" => at})
    end)

    :ok
  end

  defp app! do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])

    for {k, v} <- [
          {"app_id", "4242"},
          {"app_private_key", pem},
          {"app_installation_id", "777"},
          {"app_account", "acme"}
        ],
        do: :ok = Secret.set_secret("github", k, v, "test", authorize?: false)

    OpsCenter.Factory.create!(:project, %{
      slug: "gh-widgets-#{System.unique_integer([:positive])}",
      repo: "git@github.com:acme/widgets.git"
    })
  end

  defp grant(type \\ :github_token_minter, caps \\ [:mint_github_token]) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(type,
        subject: "agents/github_token",
        slug: "agents",
        capabilities: caps
      )

    token
  end

  defp call(conn, bearer, body \\ @body) do
    conn
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> put_req_header("content-type", "application/json")
    |> post(@path, body)
  end

  test "the shared internal bearer is refused", %{conn: conn} do
    app!()
    assert %{"error" => "forbidden"} = conn |> call(@shared) |> json_response(403)
  end

  test "another grant type, or a minter grant without the capability, is refused", %{conn: conn} do
    app!()
    assert conn |> call(grant(:ssh_cert_minter, [:mint_ssh_cert])) |> json_response(403)
    assert build_conn() |> call(grant(:github_token_minter, [])) |> json_response(403)
  end

  test "a minter grant gets a narrow token; the log names who, repo and permissions, never the token",
       %{conn: conn} do
    app!()
    bearer = grant()
    # the mint is logged at info; the test env logs warnings only
    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log([level: :info], fn ->
        conn = call(conn, bearer)
        assert %{"token" => "ghs_secret_value", "expires_at" => _} = json_response(conn, 200)
        assert get_resp_header(conn, "cache-control") == ["no-store"]
      end)

    assert log =~ "agents/github_token"
    assert log =~ "acme/widgets"
    assert log =~ "statuses"
    refute log =~ "ghs_secret_value"
    refute log =~ bearer
  end

  test "bad requests are 400s, not mint attempts", %{conn: conn} do
    app!()
    bearer = grant()

    assert %{"error" => "bad_repo"} =
             conn
             |> call(bearer, %{"repo" => "nope", "permissions" => %{"statuses" => "write"}})
             |> json_response(400)

    assert %{"error" => "permission_not_allowed"} =
             build_conn()
             |> call(bearer, %{
               "repo" => "acme/widgets",
               "permissions" => %{"administration" => "write"}
             })
             |> json_response(400)

    assert %{"error" => "repo_not_in_installation"} =
             build_conn()
             |> call(bearer, %{
               "repo" => "other/widgets",
               "permissions" => %{"statuses" => "write"}
             })
             |> json_response(403)
  end

  test "a repo no project uses is refused, even inside the installation", %{conn: conn} do
    app!()

    assert %{"error" => "repo_not_managed"} =
             conn
             |> call(grant(), %{
               "repo" => "acme/payroll",
               "permissions" => %{"contents" => "write"}
             })
             |> json_response(403)
  end

  test "a nested permission value is a 400, and odd keys don't reach the log raw", %{conn: conn} do
    app!()

    log =
      capture_log(fn ->
        assert %{"error" => "bad_permission_level"} =
                 conn
                 |> call(grant(), %{
                   "repo" => "acme/widgets",
                   "permissions" => %{"contents" => %{"a" => 1}}
                 })
                 |> json_response(400)

        assert %{"error" => "permission_not_allowed"} =
                 build_conn()
                 |> call(grant(), %{
                   "repo" => "acme/widgets",
                   "permissions" => %{"x\nFAKE LOG LINE" => "write"}
                 })
                 |> json_response(400)
      end)

    refute log =~ "\nFAKE LOG LINE"
  end

  test "a permission the installation hasn't accepted is a 409 naming it", %{conn: conn} do
    app!()

    Req.Test.stub(@stub, fn
      %{method: "GET"} = conn -> Req.Test.json(conn, %{"permissions" => %{"contents" => "read"}})
      conn -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{})
    end)

    assert %{"error" => "permission_not_granted", "permission" => "statuses"} =
             conn
             |> call(grant(), %{
               "repo" => "acme/widgets",
               "permissions" => %{"statuses" => "write"}
             })
             |> json_response(409)
  end

  test "without the App (OAuth or nothing) there is nothing narrow to hand out", %{conn: conn} do
    assert %{"error" => "not_app_mode"} = conn |> call(grant()) |> json_response(409)
  end
end

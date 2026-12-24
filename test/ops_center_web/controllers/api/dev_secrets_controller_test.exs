defmodule OpsCenterWeb.Api.DevSecretsControllerTest do
  @moduledoc """
  B-19: `POST /api/internal/dev-secrets/:slug` hands the coding agent one
  project's DEV secrets (service `dev/<slug>`), never production values.
  Only a `:dev_secrets_reader` grant may ask; the shared bearer never can.
  Every fetch is audited by key name; values never reach the audit or logs.
  """
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  require Logger

  @shared "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @shared)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    p = Factory.create!(:project, %{slug: "devs-#{System.unique_integer([:positive])}"})
    other = Factory.create!(:project, %{slug: "devs-other-#{System.unique_integer([:positive])}"})

    :ok =
      Secret.set_secret("dev/#{p.slug}", "STRIPE_SECRET", "sk_test_dev_value", "t", authorize?: false)

    :ok =
      Secret.set_secret("dev/#{p.slug}", "MAIL_PASSWORD", "dev-mail-pw", "t", authorize?: false)

    :ok = Secret.set_secret("dev/#{p.slug}", "not-an-env-name", "x", "t", authorize?: false)
    # Never returned: production service, another project's dev set.
    :ok = Secret.set_secret(p.slug, "STRIPE_SECRET", "sk_live_prod_value", "t", authorize?: false)
    :ok = Secret.set_secret("dev/#{other.slug}", "OTHER_KEY", "other-dev", "t", authorize?: false)

    %{p: p, other: other}
  end

  defp grant(type \\ :dev_secrets_reader, caps \\ [:read_dev_secrets]) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(type,
        subject: "agents/dev_secrets",
        slug: "agents",
        capabilities: caps
      )

    token
  end

  defp call(conn, bearer, slug) do
    conn
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/internal/dev-secrets/#{slug}", %{})
  end

  test "a reader grant gets exactly the project's dev set, uncached", %{conn: conn, p: p} do
    conn = call(conn, grant(), p.slug)

    assert %{"project" => slug, "env" => env, "skipped" => ["not-an-env-name"]} =
             json_response(conn, 200)

    assert slug == p.slug
    assert env == %{"STRIPE_SECRET" => "sk_test_dev_value", "MAIL_PASSWORD" => "dev-mail-pw"}
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "an inactive dev key is not returned", %{conn: conn, p: p} do
    {:ok, s} = Secret.get_by_service_and_key("dev/#{p.slug}", "MAIL_PASSWORD", authorize?: false)

    s
    |> Ash.Changeset.for_update(:update, %{is_active: false}, authorize?: false)
    |> Ash.update!()

    assert %{"env" => env} = conn |> call(grant(), p.slug) |> json_response(200)
    refute Map.has_key?(env, "MAIL_PASSWORD")
  end

  test "the shared bearer, another grant type and a reader without the capability are refused",
       %{conn: conn, p: p} do
    assert conn |> call(@shared, p.slug) |> json_response(403)

    assert build_conn()
           |> call(grant(:github_token_minter, [:mint_github_token]), p.slug)
           |> json_response(403)

    assert build_conn() |> call(grant(:dev_secrets_reader, []), p.slug) |> json_response(403)
  end

  test "an unknown project is 404; a platform project is 403", %{conn: conn, p: p} do
    assert conn |> call(grant(), "no-such-project") |> json_response(404)

    OpsCenter.Repo.query!("UPDATE projects SET system = true WHERE id = $1", [
      Ecto.UUID.dump!(p.id)
    ])

    assert build_conn() |> call(grant(), p.slug) |> json_response(403)
  end

  test "each fetch is audited by key name; no value reaches the audit or the log", %{
    conn: conn,
    p: p
  } do
    log =
      capture_log(fn ->
        Logger.configure(level: :info)
        assert conn |> call(grant(), p.slug) |> json_response(200)
      end)

    Logger.configure(level: :warning)

    assert [row] = Enum.filter(OperatorAction.list!(authorize?: false), &(&1.project_id == p.id))
    assert row.action_type == :dev_secrets_fetched
    assert row.outcome == :ok
    assert row.reason =~ "MAIL_PASSWORD"
    assert row.reason =~ "STRIPE_SECRET"
    assert row.reason =~ "agents/dev_secrets"

    for v <- ["sk_test_dev_value", "dev-mail-pw", "sk_live_prod_value"] do
      refute inspect(row) =~ v
      refute log =~ v
    end
  end

  test "more than 30 fetches a minute per grant is 429", %{p: p} do
    Application.put_env(:ops_center, :disable_rate_limit, false)
    on_exit(fn -> Application.put_env(:ops_center, :disable_rate_limit, true) end)
    bearer = grant()

    for _ <- 1..30, do: assert(build_conn() |> call(bearer, p.slug) |> json_response(200))
    conn = call(build_conn(), bearer, p.slug)
    assert json_response(conn, 429)
    assert [_] = get_resp_header(conn, "retry-after")
  end

  test "the grant reaches a project only with DEV_SECRETS=enabled" do
    on =
      Factory.create!(:project, %{
        slug: "devs-on-#{System.unique_integer([:positive])}",
        config: %{"DEV_SECRETS" => "enabled"}
      })

    off = Factory.create!(:project, %{slug: "devs-off-#{System.unique_integer([:positive])}"})

    assert is_binary(EnvBuilder.platform_env_map(on, "server4")["OPS_CENTER_DEV_SECRETS_GRANT"])

    refute Map.has_key?(
             EnvBuilder.platform_env_map(off, "server4"),
             "OPS_CENTER_DEV_SECRETS_GRANT"
           )
  end
end

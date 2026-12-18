defmodule OpsCenterWeb.Api.ProjectDomainsControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  require Ash.Query

  @token "test-internal-token"

  setup do
    prev_token = Application.get_env(:ops_center, :internal_api_token)
    prev_authority = Application.get_env(:ops_center, :acme_authority)

    Application.put_env(:ops_center, :internal_api_token, @token)
    # The DELETE path revokes certs over SSH on the ACME authority; point it at
    # localhost so the background task fails fast instead of ssh-ing at a fleet
    # host from the test run.
    Application.put_env(:ops_center, :acme_authority, "localhost")

    on_exit(fn ->
      if is_nil(prev_token),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev_token)

      if is_nil(prev_authority),
        do: Application.delete_env(:ops_center, :acme_authority),
        else: Application.put_env(:ops_center, :acme_authority, prev_authority)
    end)

    :ok
  end

  # B-1971: the only accepted credential is the project's own :project_domains
  # grant (what EnvBuilder delivers as OPS_CENTER_DOMAINS_TOKEN).
  defp authed(conn, slug, capabilities \\ [:domains_write]) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(:project_domains,
        subject: "#{slug}/domains",
        slug: slug,
        capabilities: capabilities
      )

    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  defp shared_bearer(conn), do: put_req_header(conn, "authorization", "Bearer #{@token}")

  # target_servers: [] keeps HAProxyConfigSync's edge list empty within the test
  # transaction, so the background routing sync makes zero cross-host RPCs.
  defp project(attrs),
    do:
      Factory.create!(
        :project,
        Map.merge(%{slug: "pdom-#{System.unique_integer([:positive])}", target_servers: []}, attrs)
      )

  test "rejects without a bearer token", %{conn: conn} do
    assert conn |> get("/api/internal/projects/whatever/domains") |> json_response(401)
    assert conn |> post("/api/internal/projects/whatever/domains", %{}) |> json_response(401)
  end

  test "404s for an unknown project", %{conn: conn} do
    assert conn
           |> authed("no-such-project")
           |> get("/api/internal/projects/no-such-project/domains")
           |> json_response(404)
  end

  test "index lists domains with primary flag and cert rows", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: ["extra.pdom.test"]})

    body =
      conn
      |> authed(p.slug)
      |> get("/api/internal/projects/#{p.slug}/domains")
      |> json_response(200)

    by_domain = Map.new(body["domains"], &{&1["domain"], &1})
    assert by_domain["pdom.test"]["primary"] == true
    assert by_domain["extra.pdom.test"]["primary"] == false
    assert body["domains"] |> hd() |> Map.has_key?("certificate")
  end

  test "create registers the apex + www pair and reports them", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: []})

    body =
      conn
      |> authed(p.slug)
      |> post("/api/internal/projects/#{p.slug}/domains", %{
        "domain" => "Community-Example.org"
      })
      |> json_response(201)

    assert body["status"] == "added"
    assert "community-example.org" in body["added"]
    assert "www.community-example.org" in body["added"]
    assert "community-example.org" in body["domains"]

    reloaded = Project.by_slug!(p.slug, authorize?: false)
    assert "community-example.org" in (reloaded.domains || [])
    assert "www.community-example.org" in (reloaded.domains || [])
  end

  test "create is idempotent when the pair already exists", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: ["dups.test", "www.dups.test"]})

    body =
      conn
      |> authed(p.slug)
      |> post("/api/internal/projects/#{p.slug}/domains", %{"domain" => "dups.test"})
      |> json_response(200)

    assert body["status"] == "already_present"
    assert body["added"] == []
  end

  test "create rejects unroutable names", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: []})

    assert conn
           |> authed(p.slug)
           |> post("/api/internal/projects/#{p.slug}/domains", %{"domain" => "*.evil.test"})
           |> json_response(422)

    assert conn
           |> authed(p.slug)
           |> post("/api/internal/projects/#{p.slug}/domains", %{"domain" => "not a domain"})
           |> json_response(422)

    assert Project.by_slug!(p.slug, authorize?: false).domains in [[], nil]
  end

  test "delete refuses the primary domain", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: []})

    assert conn
           |> authed(p.slug)
           |> delete("/api/internal/projects/#{p.slug}/domains/pdom.test")
           |> json_response(400)
  end

  test "delete removes the apex + www pair", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: ["gone.test", "www.gone.test", "kept.test"]})

    body =
      conn
      |> authed(p.slug)
      |> delete("/api/internal/projects/#{p.slug}/domains/gone.test")
      |> json_response(200)

    assert body["status"] == "removed"
    assert Enum.sort(body["removed"]) == ["gone.test", "www.gone.test"]
    assert "kept.test" in body["domains"]

    reloaded = Project.by_slug!(p.slug, authorize?: false)
    refute "gone.test" in (reloaded.domains || [])
    refute "www.gone.test" in (reloaded.domains || [])
    assert "kept.test" in (reloaded.domains || [])
  end

  test "delete of an unmanaged name is a no-op", %{conn: conn} do
    p = project(%{domain: "pdom.test", domains: ["kept.test"]})

    body =
      conn
      |> authed(p.slug)
      |> delete("/api/internal/projects/#{p.slug}/domains/never-added.test")
      |> json_response(200)

    assert body["status"] == "not_present"
    assert body["removed"] == []
  end

  describe "B-1971: only the project's own domains grant is accepted" do
    test "the shared INTERNAL_API_TOKEN bearer is refused on every route", %{conn: conn} do
      p = project(%{domain: "pdom.test", domains: ["kept.test"]})
      base = "/api/internal/projects/#{p.slug}/domains"

      assert conn |> shared_bearer() |> get(base) |> json_response(403)
      assert conn |> shared_bearer() |> post(base, %{"domain" => "x.test"}) |> json_response(403)
      assert conn |> shared_bearer() |> delete(base <> "/kept.test") |> json_response(403)

      assert Project.by_slug!(p.slug, authorize?: false).domains == ["kept.test"]
    end

    test "another project's grant is refused", %{conn: conn} do
      victim = project(%{domain: "pdom.test", domains: ["kept.test"]})
      attacker = project(%{domain: "other.test", domains: []})

      assert conn
             |> authed(attacker.slug)
             |> delete("/api/internal/projects/#{victim.slug}/domains/kept.test")
             |> json_response(403)

      assert Project.by_slug!(victim.slug, authorize?: false).domains == ["kept.test"]
    end

    test "a grant without :domains_write is refused", %{conn: conn} do
      p = project(%{domain: "pdom.test", domains: []})

      assert conn
             |> authed(p.slug, [:heartbeat_write])
             |> post("/api/internal/projects/#{p.slug}/domains", %{"domain" => "x.test"})
             |> json_response(403)
    end
  end

  test "delete drops the removed names' certificate status rows (no orphaned TLS monitors)", %{
    conn: conn
  } do
    p = project(%{domain: "pdom.test", domains: ["gone.test", "www.gone.test", "kept.test"]})

    for d <- ~w(gone.test www.gone.test kept.test) do
      CertificateStatus
      |> Ash.Changeset.for_create(:record, %{
        domain: d,
        project_slug: p.slug,
        error: "dns_not_resolved"
      })
      |> Ash.create!(authorize?: false)
    end

    conn
    |> authed(p.slug)
    |> delete("/api/internal/projects/#{p.slug}/domains/gone.test")
    |> json_response(200)

    left =
      CertificateStatus
      |> Ash.Query.filter(project_slug == ^p.slug)
      |> Ash.read!(authorize?: false)

    assert Enum.map(left, & &1.domain) == ["kept.test"]
  end
end

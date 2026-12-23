defmodule OpsCenterWeb.Api.ArtifactControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory

  require Ash.Query

  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    # These tests exercise queue/artifact semantics with the shared bearer.
    # B-4841 made `:refuse` the default; the auth matrix itself is covered in
    # RequireBuildWorkerTest, so this suite opts into the legacy switch.
    prev_mode = Application.get_env(:ops_center, :build_api_shared_bearer)
    Application.put_env(:ops_center, :build_api_shared_bearer, :allow)

    on_exit(fn ->
      if is_nil(prev_mode),
        do: Application.delete_env(:ops_center, :build_api_shared_bearer),
        else: Application.put_env(:ops_center, :build_api_shared_bearer, prev_mode)
    end)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    project = Factory.create!(:project, %{slug: "art-#{System.unique_integer([:positive])}"})

    # B-106: present_on / inventory now resolve the inbound server name
    # against the servers table (canonical name OR OS hostname). Create the
    # two canonical hosts with their real OS hostnames so the resolver works.
    ensure_server("server1", "opscenter1")
    ensure_server("server2", "opscenter2")

    %{project: project}
  end

  defp ensure_server(name, hostname) do
    case OpsCenter.Domain.Server.by_name(name, authorize?: false, not_found_error?: false) do
      {:ok, %{} = s} -> s
      _ -> Factory.create!(:server, %{name: name, hostname: hostname})
    end
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  describe "POST /api/internal/artifacts" do
    test "rejects without bearer token", %{conn: conn} do
      conn = post(conn, "/api/internal/artifacts", %{})
      assert json_response(conn, 401)
    end

    test "creates an artifact", %{conn: conn, project: project} do
      body = %{
        "project_slug" => project.slug,
        "artifact_hash" => "abcdef0123456789",
        "source_ref" => "deadbeef",
        "source_branch" => "main",
        "size_bytes" => 12_345,
        "status" => "building"
      }

      conn = conn |> authed() |> post("/api/internal/artifacts", body)
      assert %{"status" => "ok", "artifact_status" => "building"} = json_response(conn, 200)

      {:ok, artifact} =
        BuildArtifact.for_hash(project.id, "abcdef0123456789", authorize?: false)

      assert artifact.status == :building
      assert artifact.source_ref == "deadbeef"
    end

    test "B-2021: stores the range's tickets; an absent key stays nil (unknown)", %{
      conn: conn,
      project: project
    } do
      # Arrange
      body = %{
        "project_slug" => project.slug,
        "artifact_hash" => "b2021000000000a",
        "source_ref" => "deadbeef",
        "status" => "building",
        "tickets" => ["B-12", "B-2016"]
      }

      # Act
      conn |> authed() |> post("/api/internal/artifacts", body)

      build_conn()
      |> authed()
      |> post(
        "/api/internal/artifacts",
        Map.put(Map.delete(body, "tickets"), "artifact_hash", "b2021000000000b")
      )

      # Assert
      {:ok, [with, without]} =
        BuildArtifact
        |> Ash.Query.filter(project_id == ^project.id)
        |> Ash.Query.sort(:artifact_hash)
        |> Ash.read(authorize?: false)

      assert with.tickets == ["B-12", "B-2016"]
      assert is_nil(without.tickets)
    end

    test "B-4874: stores the verified release tag and its signer", %{conn: conn, project: project} do
      body = %{
        "project_slug" => project.slug,
        "artifact_hash" => "b4874000000000a",
        "source_ref" => String.duplicate("a", 40),
        "status" => "building",
        "release_tag" => "v1.2.0",
        "release_tag_signer" => "SHA256:abc"
      }

      conn |> authed() |> post("/api/internal/artifacts", body)

      {:ok, [artifact]} =
        BuildArtifact
        |> Ash.Query.filter(project_id == ^project.id)
        |> Ash.read(authorize?: false)

      assert artifact.release_tag == "v1.2.0"
      assert artifact.release_tag_signer == "SHA256:abc"
    end

    test "B-4874: a verified rebuild of an existing artifact records its tag", %{
      conn: conn,
      project: project
    } do
      body = %{
        "project_slug" => project.slug,
        "artifact_hash" => "b4874000000000b",
        "source_ref" => String.duplicate("a", 40),
        "status" => "building"
      }

      conn |> authed() |> post("/api/internal/artifacts", body)

      build_conn()
      |> authed()
      |> post(
        "/api/internal/artifacts",
        Map.merge(body, %{"release_tag" => "v1.2.0", "release_tag_signer" => "SHA256:abc"})
      )

      {:ok, [artifact]} =
        BuildArtifact
        |> Ash.Query.filter(project_id == ^project.id)
        |> Ash.read(authorize?: false)

      assert artifact.release_tag == "v1.2.0"
      assert artifact.release_tag_signer == "SHA256:abc"
    end

    test "B-5263: stores the app's anonymisation rules; absent stays nil", %{
      conn: conn,
      project: project
    } do
      rules = "version: 1\ntables:\n  sessions: truncate_table\n"

      base = %{
        "project_slug" => project.slug,
        "source_ref" => String.duplicate("a", 40),
        "status" => "building"
      }

      conn
      |> authed()
      |> post(
        "/api/internal/artifacts",
        Map.merge(base, %{"artifact_hash" => "b5263a", "anonymise_rules" => rules})
      )

      conn
      |> authed()
      |> post("/api/internal/artifacts", Map.put(base, "artifact_hash", "b5263b"))

      assert {:ok, %{anonymise_rules: ^rules}} =
               BuildArtifact.for_hash(project.id, "b5263a", authorize?: false)

      assert {:ok, %{anonymise_rules: nil}} =
               BuildArtifact.for_hash(project.id, "b5263b", authorize?: false)
    end

    test "B-5263: refuses a rules file over the size cap", %{conn: conn, project: project} do
      body = %{
        "project_slug" => project.slug,
        "artifact_hash" => "b5263c",
        "status" => "building",
        "anonymise_rules" => String.duplicate("#", 300_000)
      }

      conn = conn |> authed() |> post("/api/internal/artifacts", body)
      assert json_response(conn, 400)["error"] =~ "anonymise_rules"
    end

    test "is idempotent on (project, hash)", %{conn: conn, project: project} do
      body = %{
        "project_slug" => project.slug,
        "artifact_hash" => "rerunhash",
        "status" => "building"
      }

      conn |> authed() |> post("/api/internal/artifacts", body)
      conn2 = conn |> authed() |> post("/api/internal/artifacts", body)
      assert json_response(conn2, 200)["note"] == "already_existed"
    end

    test "404 for unknown project", %{conn: conn} do
      body = %{"project_slug" => "nope", "artifact_hash" => "x"}
      conn = conn |> authed() |> post("/api/internal/artifacts", body)
      assert json_response(conn, 404)["error"] == "project_not_found"
    end
  end

  describe "POST /api/internal/artifacts/:hash/status" do
    test "transitions building -> ready", %{conn: conn, project: project} do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "h1",
        "status" => "building"
      })

      conn =
        conn
        |> authed()
        |> post("/api/internal/artifacts/h1/status", %{
          "project_slug" => project.slug,
          "status" => "ready"
        })

      assert json_response(conn, 200)["artifact_status"] == "ready"

      {:ok, artifact} = BuildArtifact.for_hash(project.id, "h1", authorize?: false)
      assert artifact.status == :ready
    end

    test "rejects invalid status", %{conn: conn, project: project} do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "h2"
      })

      conn =
        conn
        |> authed()
        |> post("/api/internal/artifacts/h2/status", %{
          "project_slug" => project.slug,
          "status" => "weird"
        })

      assert json_response(conn, 400)
    end
  end

  describe "POST /api/internal/artifacts/:hash/present_on" do
    test "appends to present_on_servers", %{conn: conn, project: project} do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "h3"
      })

      conn
      |> authed()
      |> post("/api/internal/artifacts/h3/present_on", %{
        "project_slug" => project.slug,
        "server_name" => "server1"
      })

      conn
      |> authed()
      |> post("/api/internal/artifacts/h3/present_on", %{
        "project_slug" => project.slug,
        "server_name" => "server2"
      })

      {:ok, artifact} = BuildArtifact.for_hash(project.id, "h3", authorize?: false)
      assert artifact.present_on_servers == ["server1", "server2"]
    end

    test "B-106: an OS hostname is normalized to the canonical server name", %{
      conn: conn,
      project: project
    } do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "h6"
      })

      # fusebox historically posted the OS hostname (opscenter1), not server1.
      conn
      |> authed()
      |> post("/api/internal/artifacts/h6/present_on", %{
        "project_slug" => project.slug,
        "server_name" => "opscenter1"
      })

      {:ok, artifact} = BuildArtifact.for_hash(project.id, "h6", authorize?: false)
      # Stored canonical, NOT the hostname flavor.
      assert artifact.present_on_servers == ["server1"]
    end

    test "B-106: an unknown server name is rejected, not stored", %{conn: conn, project: project} do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "h7"
      })

      resp =
        conn
        |> authed()
        |> post("/api/internal/artifacts/h7/present_on", %{
          "project_slug" => project.slug,
          "server_name" => "rogue-host-9"
        })

      assert resp.status == 422
      {:ok, artifact} = BuildArtifact.for_hash(project.id, "h7", authorize?: false)
      assert artifact.present_on_servers == []
    end
  end

  describe "POST /api/internal/artifacts/inventory (B-106 + B-110)" do
    test "additive: marks reported artifacts present on the (normalized) host", %{
      conn: conn,
      project: project
    } do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "inv1"
      })

      conn
      |> authed()
      |> post("/api/internal/artifacts/inventory", %{
        # hostname flavor — must normalize to server1
        "host" => "opscenter1",
        "artifacts" => [%{"slug" => project.slug, "hash" => "inv1", "present" => true}]
      })

      {:ok, a} = BuildArtifact.for_hash(project.id, "inv1", authorize?: false)
      assert a.present_on_servers == ["server1"]
    end

    test "B-110 subtractive: a hash absent from the report is stripped from the host", %{
      conn: conn,
      project: project
    } do
      # gone1 was believed present on server1; missing2 is genuinely on disk.
      make_ready(conn, project, "gone1", ["server1", "server2"])
      make_ready(conn, project, "keep2", ["server1"])

      # server1's complete inventory contains keep2 but NOT gone1.
      conn
      |> authed()
      |> post("/api/internal/artifacts/inventory", %{
        "host" => "server1",
        "artifacts" => [%{"slug" => project.slug, "hash" => "keep2", "present" => true}]
      })

      {:ok, gone1} = BuildArtifact.for_hash(project.id, "gone1", authorize?: false)
      {:ok, keep2} = BuildArtifact.for_hash(project.id, "keep2", authorize?: false)

      # server1 stripped from gone1 (absent from its inventory); server2 untouched.
      assert gone1.present_on_servers == ["server2"]
      assert keep2.present_on_servers == ["server1"]
    end

    test "B-110 guard: an empty report strips nothing", %{conn: conn, project: project} do
      make_ready(conn, project, "safe1", ["server1", "server2"])

      conn
      |> authed()
      |> post("/api/internal/artifacts/inventory", %{
        "host" => "server1",
        "artifacts" => []
      })

      {:ok, safe1} = BuildArtifact.for_hash(project.id, "safe1", authorize?: false)
      assert Enum.sort(safe1.present_on_servers) == ["server1", "server2"]
    end

    test "B-106: an unknown host skips the whole report (422)", %{conn: conn, project: project} do
      make_ready(conn, project, "x1", ["server1"])

      resp =
        conn
        |> authed()
        |> post("/api/internal/artifacts/inventory", %{
          "host" => "rogue-host-9",
          "artifacts" => [%{"slug" => project.slug, "hash" => "x1", "present" => true}]
        })

      assert resp.status == 422
      {:ok, x1} = BuildArtifact.for_hash(project.id, "x1", authorize?: false)
      assert x1.present_on_servers == ["server1"]
    end
  end

  defp make_ready(conn, project, hash, servers) do
    conn
    |> authed()
    |> post("/api/internal/artifacts", %{"project_slug" => project.slug, "artifact_hash" => hash})

    for s <- servers do
      conn
      |> authed()
      |> post("/api/internal/artifacts/#{hash}/present_on", %{
        "project_slug" => project.slug,
        "server_name" => s
      })
    end
  end

  describe "promotion: artifact :ready -> intent.desired_version <- hash" do
    test "intent.desired_version flips from git SHA to artifact_hash", %{
      conn: conn,
      project: project
    } do
      git_sha = "0011223344556677889900112233445566778899"

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_source_ref: git_sha,
          source_ref: git_sha,
          source_branch: "main",
          replica_servers: ["server1"]
        },
        authorize?: false
      )
      |> Ash.create!()

      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "ARTHASH",
        "source_ref" => git_sha,
        "source_branch" => "main",
        "status" => "building"
      })

      {:ok, intent_before} = ProjectIntent.for_project(project.id, authorize?: false)
      assert intent_before.desired_version == nil
      assert intent_before.desired_source_ref == git_sha

      conn
      |> authed()
      |> post("/api/internal/artifacts/ARTHASH/status", %{
        "project_slug" => project.slug,
        "status" => "ready"
      })

      {:ok, intent_after} = ProjectIntent.for_project(project.id, authorize?: false)
      assert intent_after.desired_version == "ARTHASH"
    end

    test "stale artifact for an older source_ref is not promoted", %{
      conn: conn,
      project: project
    } do
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_source_ref: "newer-sha",
          source_ref: "newer-sha",
          source_branch: "main",
          replica_servers: ["server1"]
        },
        authorize?: false
      )
      |> Ash.create!()

      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => project.slug,
        "artifact_hash" => "STALEHASH",
        "source_ref" => "older-sha",
        "source_branch" => "main",
        "status" => "ready"
      })

      {:ok, intent} = ProjectIntent.for_project(project.id, authorize?: false)
      # desired_source_ref stays at the newer push; stale artifact does not
      # promote desired_version.
      assert intent.desired_source_ref == "newer-sha"
      assert intent.desired_version == nil
    end
  end
end

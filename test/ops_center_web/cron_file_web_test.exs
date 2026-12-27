defmodule OpsCenterWeb.CronFileWebTest do
  @moduledoc """
  B-43: the build worker's artifact registration carries the normalised
  `.opscenter/cron.yml`, and /platform shows where the file and the DB disagree.
  """
  use OpsCenterWeb.ConnCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures
  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CronFileSync

  @token "test-internal-token"
  @file_body %{
    "version" => 1,
    "jobs" => [
      %{
        "name" => "cleanup",
        "schedule" => "*/10 * * * *",
        "timezone" => "Etc/UTC",
        "kind" => "http",
        "method" => "post",
        "path" => "/api/cron/cleanup"
      }
    ]
  }

  defp put_env(key, value) do
    prev = Application.get_env(:ops_center, key)
    Application.put_env(:ops_center, key, value)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, key),
        else: Application.put_env(:ops_center, key, prev)
    end)
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  defp artifact(project, hash) do
    {:ok, a} = BuildArtifact.for_hash(project.id, hash, authorize?: false)
    a
  end

  describe "POST /api/internal/artifacts" do
    setup do
      put_env(:internal_api_token, @token)
      put_env(:build_api_shared_bearer, :allow)
      %{project: project!()}
    end

    test "stores cron_file", %{conn: conn, project: p} do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => p.slug,
        "artifact_hash" => "h1",
        "cron_file" => @file_body
      })
      |> json_response(200)

      assert artifact(p, "h1").cron_file == @file_body
    end

    test "a re-registration of the same hash records the build's cron_file (null included)", %{
      conn: conn,
      project: p
    } do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => p.slug,
        "artifact_hash" => "h1",
        "cron_file" => @file_body
      })

      build_conn()
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => p.slug,
        "artifact_hash" => "h1",
        "cron_file" => nil
      })
      |> json_response(200)

      assert artifact(p, "h1").cron_file == nil
    end

    test "a re-registration without the key keeps the stored file", %{conn: conn, project: p} do
      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => p.slug,
        "artifact_hash" => "h1",
        "cron_file" => @file_body
      })

      build_conn()
      |> authed()
      |> post("/api/internal/artifacts", %{"project_slug" => p.slug, "artifact_hash" => "h1"})

      assert artifact(p, "h1").cron_file == @file_body
    end

    test "re-recording the desired version's file enqueues a sync; another hash does not", %{
      conn: conn,
      project: p
    } do
      for hash <- ["live", "old"] do
        build_conn()
        |> authed()
        |> post("/api/internal/artifacts", %{"project_slug" => p.slug, "artifact_hash" => hash})
      end

      ProjectIntent
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: p.id, desired_version: "live", replica_servers: []},
        authorize?: false
      )
      |> Ash.create!()

      OpsCenter.Repo.delete_all(Oban.Job)

      conn
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => p.slug,
        "artifact_hash" => "old",
        "cron_file" => @file_body
      })
      |> json_response(200)

      refute_enqueued(worker: CronFileSync)

      build_conn()
      |> authed()
      |> post("/api/internal/artifacts", %{
        "project_slug" => p.slug,
        "artifact_hash" => "live",
        "cron_file" => @file_body
      })
      |> json_response(200)

      assert_enqueued(worker: CronFileSync, args: %{"project_id" => p.id})
    end
  end

  describe "/platform" do
    test "shows the cron file vs DB panel and a mismatch", %{conn: conn} do
      p = project!()

      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: p.id, artifact_hash: "v1", status: :building, cron_file: @file_body},
        authorize?: false
      )
      |> Ash.create!()

      ProjectIntent
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: p.id, desired_version: "v1", replica_servers: []},
        authorize?: false
      )
      |> Ash.create!()

      {:ok, _view, html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/platform")

      assert html =~ "Crons: repository file vs DB"
      assert html =~ "#{p.slug}/cleanup"
      assert html =~ "missing"
    end

    test "says so when files and DB agree", %{conn: conn} do
      {:ok, _view, html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/platform")
      assert html =~ "Crons: repository file vs DB"
      assert html =~ "Every cron file matches the DB."
    end
  end
end

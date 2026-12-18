defmodule OpsCenterWeb.Api.GitHubWebhookIntentTest do
  @moduledoc """
  End-to-end test that the GitHub webhook handler writes the declarative
  control-plane state (`ProjectIntent`) alongside the legacy imperative
  dispatch.

  See `docs/future-architecture.md` Phase 1 step 4.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory

  require Ash.Query

  @secret "test-gh-webhook-secret"

  setup do
    prev_gh = Application.get_env(:ops_center, :github_webhook_secret)
    prev_internal = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :github_webhook_secret, @secret)
    # Build agent dispatch tries to use this; set a dummy so it doesn't crash
    # on missing config. We don't assert anything about the dispatch result.
    Application.put_env(:ops_center, :internal_api_token, "test-internal-token")

    on_exit(fn ->
      restore(:github_webhook_secret, prev_gh)
      restore(:internal_api_token, prev_internal)
    end)

    project =
      Factory.create!(:project, %{
        slug: "intent-hook-#{System.unique_integer([:positive])}",
        repo: "your-org/intent-hook-#{System.unique_integer([:positive])}",
        branch: "main",
        target_servers: ["server1", "server2"]
      })

    %{project: project}
  end

  test "push to main upserts a ProjectIntent with the new desired version", %{
    conn: conn,
    project: project
  } do
    sha = "deadc0debeefface1234567890abcdefdeadbeef"
    body = push_payload(project.repo, sha, "main")
    signature = sign(body)

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-hub-signature-256", signature)
      |> put_req_header("x-github-event", "push")
      |> post("/api/webhooks/github", body)

    # The legacy dispatch may fail (no real build agent in tests); we don't
    # care about the response status — we care that the intent was written.
    _ = json_response(conn, conn.status)

    {:ok, intent} = ProjectIntent.for_project(project.id, authorize?: false)

    # Webhook writes desired_source_ref (git SHA). desired_version stays nil
    # until a BuildArtifact :ready promotes it. See docs/future-architecture.md §4.1.
    assert intent.desired_source_ref == sha
    assert intent.desired_version == nil
    assert intent.source_ref == sha
    assert intent.source_branch == "main"
    assert intent.replica_servers == ["server1", "server2"]
    assert intent.paused == false

    # And a BuildQueue row was enqueued for this push.
    pid = project.id

    {:ok, queued} =
      BuildQueue
      |> Ash.Query.filter(project_id == ^pid)
      |> Ash.read(authorize?: false)

    assert [%{source_ref: ^sha, status: :queued}] = queued
  end

  test "push to non-main branch does not write intent", %{conn: conn, project: project} do
    sha = "f00dface000000000000000000000000beefcafe"
    body = push_payload(project.repo, sha, "feature-x")
    signature = sign(body)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", signature)
    |> put_req_header("x-github-event", "push")
    |> post("/api/webhooks/github", body)

    pid = project.id

    {:ok, intents} =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^pid)
      |> Ash.read(authorize?: false)

    assert intents == []
  end

  test "push for unknown repo does not write any intent", %{conn: conn} do
    sha = "abc1234abc1234abc1234abc1234abc1234abc12"
    body = push_payload("your-org/never-registered-repo", sha, "main")
    signature = sign(body)

    before_count = intent_count()

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", signature)
    |> put_req_header("x-github-event", "push")
    |> post("/api/webhooks/github", body)

    assert intent_count() == before_count
  end

  test "second push updates the intent's desired_version (upsert)", %{
    conn: conn,
    project: project
  } do
    sha1 = "1111111111111111111111111111111111111111"
    sha2 = "2222222222222222222222222222222222222222"

    do_push(conn, project.repo, sha1)
    do_push(conn, project.repo, sha2)

    {:ok, intent} = ProjectIntent.for_project(project.id, authorize?: false)
    assert intent.desired_source_ref == sha2
    assert intent.desired_version == nil

    # Still exactly one intent per project
    pid = project.id

    {:ok, intents} =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^pid)
      |> Ash.read(authorize?: false)

    assert length(intents) == 1
  end

  test "push to a paused project does NOT un-pause it (operator override holds)", %{
    conn: conn,
    project: project
  } do
    # First push creates the intent, then the operator pauses it.
    do_push(conn, project.repo, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    {:ok, _} = ProjectIntent.pause(project.id, authorize?: false)
    {:ok, before} = ProjectIntent.for_project(project.id, authorize?: false)
    assert before.paused

    # A subsequent push (the upsert path) must update the source ref but leave
    # paused untouched — regression for :paused having been in upsert_fields.
    sha2 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    do_push(conn, project.repo, sha2)

    {:ok, after_push} = ProjectIntent.for_project(project.id, authorize?: false)
    assert after_push.paused, "webhook push must not resume a paused project"
    assert after_push.desired_source_ref == sha2
  end

  defp do_push(conn, repo, sha) do
    body = push_payload(repo, sha, "main")
    signature = sign(body)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-hub-signature-256", signature)
    |> put_req_header("x-github-event", "push")
    |> post("/api/webhooks/github", body)
  end

  defp push_payload(repo, sha, branch) do
    Jason.encode!(%{
      "ref" => "refs/heads/#{branch}",
      "repository" => %{"full_name" => repo},
      "head_commit" => %{"id" => sha, "message" => "test commit"},
      "pusher" => %{"name" => "tester"},
      "commits" => []
    })
  end

  defp sign(body) do
    "sha256=" <>
      (:hmac |> :crypto.mac(:sha256, @secret, body) |> Base.encode16(case: :lower))
  end

  defp intent_count do
    {:ok, all} = Ash.read(ProjectIntent, authorize?: false)
    length(all)
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, prev), do: Application.put_env(:ops_center, key, prev)
end

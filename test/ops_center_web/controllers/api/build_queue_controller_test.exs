defmodule OpsCenterWeb.Api.BuildQueueControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.Factory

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

    project =
      Factory.create!(:project, %{
        slug: "bqc-#{System.unique_integer([:positive])}",
        target_servers: ["server1", "server2"]
      })

    %{project: project}
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  describe "B-4874: release builds" do
    test "a row with verify_tag carries the tag and the channel's signers", %{
      conn: conn,
      project: project
    } do
      signers =
        ~s(releases@example namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYnyNXuN2yKMbjZU3bPtMvCR6rb3o8ByOoB/3DHp/Ka\n)

      {:ok, _} =
        ReleaseChannel.set_signers(ReleaseChannel.get(), %{allowed_signers: signers}, authorize?: false)

      {:ok, _} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{
            project_id: project.id,
            source_ref: String.duplicate("a", 40),
            source_branch: "v1.2.0",
            verify_tag: "v1.2.0"
          },
          authorize?: false
        )
        |> Ash.create()

      payload =
        conn
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "build@host"})
        |> json_response(200)

      assert payload["verify_tag"] == "v1.2.0"
      assert payload["allowed_signers"] == String.trim(signers)
    end

    test "an ordinary row has neither key", %{conn: conn, project: project} do
      {:ok, _} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "deadbeef", source_branch: "main"},
          authorize?: false
        )
        |> Ash.create()

      payload =
        conn
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "build@host"})
        |> json_response(200)

      refute Map.has_key?(payload, "verify_tag")
      refute Map.has_key?(payload, "allowed_signers")
    end
  end

  describe "POST /api/internal/build-queue/claim" do
    test "rejects without token", %{conn: conn} do
      conn = post(conn, "/api/internal/build-queue/claim", %{})
      assert json_response(conn, 401)
    end

    test "204 when queue is empty", %{conn: conn} do
      conn = conn |> authed() |> post("/api/internal/build-queue/claim", %{})
      assert conn.status == 204
    end

    test "claims oldest queued, returns project payload, transitions to :building",
         %{conn: conn, project: project} do
      {:ok, _} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "deadbeef", source_branch: "main"},
          authorize?: false
        )
        |> Ash.create()

      conn =
        conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "build@host"})

      payload = json_response(conn, 200)

      assert payload["project_slug"] == project.slug
      assert payload["source_ref"] == "deadbeef"
      assert payload["source_branch"] == "main"
      assert payload["target_servers"] == ["server1", "server2"]
      assert is_binary(payload["build_queue_id"])

      {:ok, claimed} = Ash.get(BuildQueue, payload["build_queue_id"], authorize?: false)
      assert claimed.status == :building
      assert claimed.claimed_by == "build@host"
    end

    test "claims globally — picks oldest-waiting project's HEAD", %{conn: conn, project: project} do
      other_project =
        Factory.create!(:project, %{slug: "bqc-other-#{System.unique_integer([:positive])}"})

      # other_project queues first (oldest-waiting project).
      {:ok, other_row} = enqueued(other_project, "other-sha")

      Process.sleep(2)

      # project queues later (newer-waiting project).
      {:ok, _project_row} = enqueued(project, "project-sha")

      # Claim should pick other_project (it has been waiting longer) even
      # though project's row has a later inserted_at.
      conn = conn |> authed() |> post("/api/internal/build-queue/claim", %{})
      payload = json_response(conn, 200)
      assert payload["build_queue_id"] == other_row.id
      assert payload["source_ref"] == "other-sha"
    end

    test "skips a project that already has a :building row, claims another project's queued",
         %{conn: conn, project: project} do
      other =
        Factory.create!(:project, %{
          slug: "bqc-other-#{System.unique_integer([:positive])}",
          target_servers: ["server1"]
        })

      # Project A: one row already :building (a previous claim that hasn't
      # finished yet). Project B: one row :queued.
      {:ok, building} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "in-flight"},
          authorize?: false
        )
        |> Ash.create()

      {:ok, _} =
        building
        |> Ash.Changeset.for_update(:claim, %{worker_node: "build1@host"}, authorize?: false)
        |> Ash.update()

      Process.sleep(2)

      # Project A: a NEWER queued row should be skipped because A is busy.
      {:ok, _a_queued} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "later-A"},
          authorize?: false
        )
        |> Ash.create()

      # Project B: a queued row is eligible.
      {:ok, b_queued} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: other.id, source_ref: "B-job"},
          authorize?: false
        )
        |> Ash.create()

      conn =
        conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "build2@host"})

      payload = json_response(conn, 200)
      assert payload["build_queue_id"] == b_queued.id
      assert payload["source_ref"] == "B-job"
    end

    test "two concurrent claimers never receive the same row", %{conn: conn, project: project} do
      # A single queued row + two simultaneous claimers. One must get the
      # payload, the other must get 204. (The atomic SKIP LOCKED claim
      # guarantees no double-claim.)
      {:ok, _} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "race-1"},
          authorize?: false
        )
        |> Ash.create()

      task_a =
        Task.async(fn ->
          conn
          |> Phoenix.ConnTest.recycle()
          |> authed()
          |> post("/api/internal/build-queue/claim", %{worker_node: "A"})
          |> Map.get(:status)
        end)

      task_b =
        Task.async(fn ->
          conn
          |> Phoenix.ConnTest.recycle()
          |> authed()
          |> post("/api/internal/build-queue/claim", %{worker_node: "B"})
          |> Map.get(:status)
        end)

      results = [Task.await(task_a, 5_000), Task.await(task_b, 5_000)]
      assert Enum.sort(results) == [200, 204]
    end
  end

  # B-926: the claim endpoint must be idempotent per worker. If the HTTP
  # response to a successful claim is lost in transit (transport timeout —
  # routinely caused by an ops_center deploy swapping the control plane the
  # agent is talking to), the row is :building server-side while the agent
  # believes it got nothing. Before the fix that row was doubly unreachable:
  # no longer `queued`, and blocking its own project via the per-project
  # `:building` guard — so every subsequent poll returned 204 until
  # StaleBuildReaper's 90-minute age bound.
  #
  # Re-offering is only safe because BuildAgent.QueuePoller has a single
  # in-flight slot and does not claim while it is occupied, so a poll is an
  # assertion of idleness. build_agent's queue_poller_idle_only_test.exs is
  # the tripwire on that property.
  describe "POST /claim — idempotency after a lost claim ack (B-926)" do
    test "re-offers the same row to the worker that already owns it",
         %{conn: conn, project: project} do
      {:ok, row} = enqueued(project, "lost-ack")

      first =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "build_agent_abc@1.2.3.4"})

      assert json_response(first, 200)["build_queue_id"] == row.id

      # The agent never saw that response. It polls again, still idle.
      second =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "build_agent_abc@1.2.3.4"})

      payload = json_response(second, 200)

      assert payload["build_queue_id"] == row.id
      assert payload["source_ref"] == "lost-ack"
      # Full project payload, same as a fresh claim — the agent can build from it.
      assert payload["project_slug"] == project.slug
      assert payload["target_servers"] == ["server1", "server2"]
    end

    test "a re-offer is a pure read: status, claimed_by and claimed_at are unchanged",
         %{conn: conn, project: project} do
      {:ok, row} = enqueued(project, "pure-read")

      conn
      |> Phoenix.ConnTest.recycle()
      |> authed()
      |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      {:ok, after_claim} = Ash.get(BuildQueue, row.id, authorize?: false)

      second =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      # The re-offer must actually have happened, or the assertions below are
      # vacuously true (a 204 mutates nothing either).
      assert json_response(second, 200)["build_queue_id"] == row.id

      {:ok, after_reoffer} = Ash.get(BuildQueue, row.id, authorize?: false)

      assert after_reoffer.status == :building
      assert after_reoffer.claimed_by == "w1@host"

      # claimed_at deliberately NOT refreshed: StaleBuildReaper must stay a
      # hard floor measured from the ORIGINAL claim, so a re-offer loop can
      # never push the age bound out indefinitely.
      assert after_reoffer.claimed_at == after_claim.claimed_at
    end

    test "does not re-offer a row claimed by a DIFFERENT worker",
         %{conn: conn, project: project} do
      {:ok, _row} = enqueued(project, "owned-by-w1")

      conn
      |> Phoenix.ConnTest.recycle()
      |> authed()
      |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      # A second builder polls. w1's in-flight row is not its to take, and the
      # project is blocked, so there is nothing for it.
      second =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "w2@host"})

      assert second.status == 204
    end

    test "the worker's own stranded row wins over another project's queued row",
         %{conn: conn, project: project} do
      other =
        Factory.create!(:project, %{
          slug: "bqc-reoffer-#{System.unique_integer([:positive])}",
          target_servers: ["server1"]
        })

      {:ok, mine} = enqueued(project, "stranded")

      conn
      |> Phoenix.ConnTest.recycle()
      |> authed()
      |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      {:ok, other_row} = enqueued(other, "other-work")

      again =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      payload = json_response(again, 200)

      # Recovering the orphan comes first — taking `other_row` instead would
      # leave the stranded row to the reaper, which is the bug.
      assert payload["build_queue_id"] == mine.id
      refute payload["build_queue_id"] == other_row.id

      {:ok, still_queued} = Ash.get(BuildQueue, other_row.id, authorize?: false)
      assert still_queued.status == :queued
    end

    test "a re-offer does not supersede rows queued after the original claim",
         %{conn: conn, project: project} do
      {:ok, claimed} = enqueued(project, "head-at-claim")

      conn
      |> Phoenix.ConnTest.recycle()
      |> authed()
      |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      # A newer push lands while the (lost) build is nominally in flight.
      {:ok, newer} = enqueued(project, "pushed-later")

      second =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      assert json_response(second, 200)["build_queue_id"] == claimed.id

      # Supersede belongs to the fresh-claim path only. A re-offer must leave
      # the newer push alone — it is still owed a build after this one lands.
      {:ok, after_reoffer} = Ash.get(BuildQueue, newer.id, authorize?: false)
      assert after_reoffer.status == :queued
    end

    test "once the stranded row finishes, the worker is offered new work again",
         %{conn: conn, project: project} do
      {:ok, row} = enqueued(project, "then-done")

      conn
      |> Phoenix.ConnTest.recycle()
      |> authed()
      |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      {:ok, next} = enqueued(project, "next-up")

      # While the stranded row is still :building, the re-offer wins over the
      # newer queued row — the agent must finish what it owns first.
      while_stranded =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      assert json_response(while_stranded, 200)["build_queue_id"] == row.id

      conn
      |> Phoenix.ConnTest.recycle()
      |> authed()
      |> post("/api/internal/build-queue/#{row.id}/done", %{artifact_hash: "hash1"})

      after_done =
        conn
        |> Phoenix.ConnTest.recycle()
        |> authed()
        |> post("/api/internal/build-queue/claim", %{worker_node: "w1@host"})

      assert json_response(after_done, 200)["build_queue_id"] == next.id
    end
  end

  describe "POST /api/internal/build-queue/:id/done" do
    test "marks row :done with the artifact_hash", %{conn: conn, project: project} do
      {:ok, row} = enqueued(project)

      conn =
        conn
        |> authed()
        |> post("/api/internal/build-queue/#{row.id}/done", %{artifact_hash: "ABC123"})

      assert json_response(conn, 200)["status"] == "ok"

      {:ok, updated} = Ash.get(BuildQueue, row.id, authorize?: false)
      assert updated.status == :done
      assert updated.artifact_hash == "ABC123"
    end

    test "404 for unknown id", %{conn: conn} do
      conn =
        conn
        |> authed()
        |> post("/api/internal/build-queue/00000000-0000-0000-0000-000000000000/done", %{
          artifact_hash: "x"
        })

      assert json_response(conn, 404)
    end
  end

  describe "POST /api/internal/build-queue/:id/failed" do
    test "marks row :failed with the error_message", %{conn: conn, project: project} do
      {:ok, row} = enqueued(project)

      conn =
        conn
        |> authed()
        |> post("/api/internal/build-queue/#{row.id}/failed", %{error_message: "compile failed"})

      assert json_response(conn, 200)["status"] == "ok"

      {:ok, updated} = Ash.get(BuildQueue, row.id, authorize?: false)
      assert updated.status == :failed
      assert updated.error_message == "compile failed"
    end
  end

  describe "supersede: claim cancels intermediate queued rows" do
    test "single queued row — no supersede, row is claimed normally",
         %{conn: conn, project: project} do
      {:ok, only_row} = enqueued(project, "sha-only")

      conn = conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "w"})
      payload = json_response(conn, 200)

      assert payload["build_queue_id"] == only_row.id
      assert payload["source_ref"] == "sha-only"

      {:ok, claimed} = Ash.get(BuildQueue, only_row.id, authorize?: false)
      assert claimed.status == :building
    end

    test "multiple queued rows for the same project — newest is claimed, others are cancelled",
         %{conn: conn, project: project} do
      {:ok, sha_a} = enqueued(project, "sha-a")
      Process.sleep(2)
      {:ok, sha_b} = enqueued(project, "sha-b")
      Process.sleep(2)
      {:ok, sha_c} = enqueued(project, "sha-c")

      conn = conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "w"})
      payload = json_response(conn, 200)

      assert payload["source_ref"] == "sha-c"
      assert payload["build_queue_id"] == sha_c.id

      {:ok, a} = Ash.get(BuildQueue, sha_a.id, authorize?: false)
      {:ok, b} = Ash.get(BuildQueue, sha_b.id, authorize?: false)
      {:ok, c} = Ash.get(BuildQueue, sha_c.id, authorize?: false)

      assert a.status == :cancelled
      assert String.starts_with?(a.error_message, "superseded by sha-c")
      assert b.status == :cancelled
      assert String.starts_with?(b.error_message, "superseded by sha-c")
      assert c.status == :building
    end

    test "superseded rows have finished_at set", %{conn: conn, project: project} do
      {:ok, sha_a} = enqueued(project, "sha-a")
      Process.sleep(2)
      {:ok, _sha_b} = enqueued(project, "sha-b")

      conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "w"})

      {:ok, a} = Ash.get(BuildQueue, sha_a.id, authorize?: false)
      assert a.status == :cancelled
      assert a.finished_at
    end

    test "rows from other projects are not cancelled", %{conn: conn, project: project} do
      other =
        Factory.create!(:project, %{
          slug: "bqc-other-#{System.unique_integer([:positive])}",
          target_servers: ["server1"]
        })

      # project: two rows (sha-b is newest — will be claimed)
      {:ok, project_a} = enqueued(project, "sha-a")
      Process.sleep(2)
      {:ok, _project_b} = enqueued(project, "sha-b")
      Process.sleep(2)
      # other project: one row (must survive the claim)
      {:ok, other_row} = enqueued(other, "sha-other")

      conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "w"})

      {:ok, a} = Ash.get(BuildQueue, project_a.id, authorize?: false)
      assert a.status == :cancelled

      {:ok, o} = Ash.get(BuildQueue, other_row.id, authorize?: false)
      assert o.status == :queued
    end

    test "cross-project FIFO: oldest-waiting project is served first even with supersede",
         %{conn: conn, project: project} do
      other =
        Factory.create!(:project, %{
          slug: "bqc-other2-#{System.unique_integer([:positive])}",
          target_servers: ["server1"]
        })

      # project queued first at t=0
      {:ok, _p1} = enqueued(project, "sha-p1")
      Process.sleep(5)
      # project pushed again at t=5 (sha-p2 is now HEAD for project)
      {:ok, _p2} = enqueued(project, "sha-p2")
      Process.sleep(5)
      # other project queued at t=10
      {:ok, _o1} = enqueued(other, "sha-o1")

      conn = conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "w"})
      payload = json_response(conn, 200)

      # project's HEAD (sha-p2) should be claimed because project waited longer than other
      assert payload["source_ref"] == "sha-p2"
    end

    test "in-flight build blocks supersede for that project; other project is claimed",
         %{conn: conn, project: project} do
      other =
        Factory.create!(:project, %{
          slug: "bqc-other3-#{System.unique_integer([:positive])}",
          target_servers: ["server1"]
        })

      # project already has a :building row
      {:ok, inflight} = enqueued(project, "sha-inflight")

      {:ok, _} =
        inflight
        |> Ash.Changeset.for_update(:claim, %{worker_node: "w1"}, authorize?: false)
        |> Ash.update()

      # project: two more queued rows accumulate
      {:ok, _} = enqueued(project, "sha-queued1")
      Process.sleep(2)
      {:ok, _} = enqueued(project, "sha-queued2")

      # other project: eligible
      {:ok, other_row} = enqueued(other, "sha-o")

      conn = conn |> authed() |> post("/api/internal/build-queue/claim", %{worker_node: "w2"})
      payload = json_response(conn, 200)

      # other project is claimed (project is blocked by in-flight build)
      assert payload["build_queue_id"] == other_row.id
    end
  end

  defp enqueued(project, source_ref \\ nil) do
    ref = source_ref || "sha-#{System.unique_integer([:positive])}"

    BuildQueue
    |> Ash.Changeset.for_create(
      :enqueue,
      %{project_id: project.id, source_ref: ref},
      authorize?: false
    )
    |> Ash.create()
  end
end

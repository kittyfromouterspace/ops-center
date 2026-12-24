defmodule OpsCenter.Crons.CronFileSyncTest do
  @moduledoc """
  B-43: an app's `.opscenter/cron.yml` (normalised by the builder onto the
  artifact) is synced into the project's file-managed crons when its desired
  version changes. Manual crons are never touched; clashes and entries the
  edge could not refuse are refused and visible on /drift.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures

  alias OpsCenter.Crons.FileSync
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronControl
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CronFileSync

  defp job(name, extra \\ %{}) do
    Map.merge(
      %{
        "name" => name,
        "schedule" => "*/10 * * * *",
        "timezone" => "Etc/UTC",
        "kind" => "http",
        "method" => "post",
        "path" => "/api/cron/#{name}"
      },
      extra
    )
  end

  defp file(jobs), do: %{"version" => 1, "jobs" => jobs}

  defp artifact!(project, hash, cron_file) do
    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, artifact_hash: hash, status: :building, cron_file: cron_file},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp desire!(project, hash) do
    case ProjectIntent.for_project(project.id, authorize?: false, not_found_error?: false) do
      {:ok, %ProjectIntent{} = i} ->
        i
        |> Ash.Changeset.for_update(:update, %{desired_version: hash}, authorize?: false)
        |> Ash.update!()

      _ ->
        ProjectIntent
        |> Ash.Changeset.for_create(
          :create,
          %{project_id: project.id, desired_version: hash, replica_servers: []},
          authorize?: false
        )
        |> Ash.create!()
    end
  end

  defp deploy!(project, hash, cron_file) do
    artifact!(project, hash, cron_file)
    desire!(project, hash)
    FileSync.sync(project.id)
  end

  defp crons(project) do
    project.id |> Cron.for_project!(authorize?: false) |> Map.new(&{&1.name, &1})
  end

  setup do
    %{project: project!()}
  end

  describe "sync/1" do
    test "creates file-managed crons with the resource defaults", %{project: p} do
      assert {:ok, report} =
               deploy!(p, "v1", file([job("cleanup"), job("report", %{"timeout_s" => 300})]))

      assert Enum.sort(report.created) == ["cleanup", "report"]

      %{"cleanup" => c, "report" => r} = crons(p)
      assert c.source == :file
      assert c.path == "/api/cron/cleanup"
      assert c.timeout_s == 60
      assert c.public == false
      assert r.timeout_s == 300
    end

    test "updates changed fields to the file (absent keys go back to defaults)", %{project: p} do
      {:ok, _} =
        deploy!(p, "v1", file([job("cleanup", %{"timeout_s" => 300, "overlap" => "allow"})]))

      {:ok, report} = deploy!(p, "v2", file([job("cleanup", %{"schedule" => "0 3 * * *"})]))

      assert report.updated == ["cleanup"]
      c = crons(p)["cleanup"]
      assert c.schedule == "0 3 * * *"
      assert c.timeout_s == 60
      assert c.overlap == :skip
    end

    test "B-55: a command entry syncs its argv, with set_cron's 300 s default timeout", %{
      project: p
    } do
      cmd =
        "scheduler"
        |> job(%{
          "kind" => "command",
          "command" => ["php", "artisan", "schedule:run"],
          "alert_on_skip" => false
        })
        |> Map.drop(["path", "method"])

      assert {:ok, %{created: ["scheduler"], refused: []}} = deploy!(p, "v1", file([cmd]))

      c = crons(p)["scheduler"]
      assert c.kind == :command
      assert c.command == ["php", "artisan", "schedule:run"]
      assert c.path == nil
      assert c.timeout_s == 300
      assert c.alert_on_skip == false
      assert c.source == :file
    end

    test "B-55: a check-in entry syncs its grace and needs no edge path", %{project: p} do
      ci =
        "export"
        |> job(%{"kind" => "checkin", "grace_s" => 1800})
        |> Map.drop(["path", "method"])

      assert {:ok, %{created: ["export"], refused: []}} = deploy!(p, "v1", file([ci]))

      c = crons(p)["export"]
      assert c.kind == :checkin
      assert c.grace_s == 1800
      assert c.path == nil
    end

    test "B-55: switching an entry's kind in the file updates the row", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("tick")]))

      cmd =
        "tick"
        |> job(%{"kind" => "command", "command" => ["true"]})
        |> Map.drop(["path", "method"])

      assert {:ok, %{updated: ["tick"], refused: []}} = deploy!(p, "v2", file([cmd]))

      c = crons(p)["tick"]
      assert c.kind == :command
      assert c.path == nil
      assert c.command == ["true"]
    end

    test "B-55: a command entry with a bad argv is refused; the rest still syncs", %{project: p} do
      bad =
        "bad"
        |> job(%{"kind" => "command", "command" => ["sh", "-c", "echo 'x'"]})
        |> Map.drop(["path", "method"])

      {:ok, report} = deploy!(p, "v1", file([bad, job("ok")]))

      assert [{"bad", reason}] = report.refused
      assert reason =~ "quote"
      assert Map.keys(crons(p)) == ["ok"]
    end

    test "an unchanged entry is not reported as updated", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      {:ok, report} = deploy!(p, "v2", file([job("cleanup")]))
      assert report.updated == []
      assert report.created == []
    end

    test "deletes file-managed crons that the file no longer lists", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup"), job("report")]))
      {:ok, report} = deploy!(p, "v2", file([job("cleanup")]))
      assert report.deleted == ["report"]
      assert Map.keys(crons(p)) == ["cleanup"]
    end

    test "never touches manual crons", %{project: p} do
      manual = cron!(p, %{name: "by-hand", path: "/api/cron/by-hand", timeout_s: 120})
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      {:ok, _} = deploy!(p, "v2", file([]))

      assert %{"by-hand" => m} = crons(p)
      assert m.source == :manual
      assert m.timeout_s == 120
      assert m.updated_at == manual.updated_at
    end

    test "a file entry named like a manual cron is refused, never overwritten", %{project: p} do
      cron!(p, %{name: "cleanup", path: "/api/cron/manual-cleanup"})
      {:ok, report} = deploy!(p, "v1", file([job("cleanup"), job("report")]))

      assert [{"cleanup", reason}] = report.refused
      assert reason =~ "manual"
      assert report.created == ["report"]
      assert %{source: :manual, path: "/api/cron/manual-cleanup"} = crons(p)["cleanup"]
    end

    test "keeps an operator's pause across syncs", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      Ash.update!(crons(p)["cleanup"], %{paused: true}, action: :update, authorize?: false)
      {:ok, _} = deploy!(p, "v2", file([job("cleanup", %{"schedule" => "0 * * * *"})]))
      assert %{paused: true, schedule: "0 * * * *"} = crons(p)["cleanup"]
    end

    test "a non-public entry the edge could not refuse is refused (fail closed)", %{project: p} do
      {:ok, report} =
        deploy!(p, "v1", file([job("odd", %{"path" => "/api/cron/a%20b"}), job("ok")]))

      assert [{"odd", reason}] = report.refused
      assert reason =~ "edge"
      assert Map.keys(crons(p)) == ["ok"]
    end

    test "an entry the resource rejects is refused; the rest still syncs", %{project: p} do
      {:ok, report} =
        deploy!(p, "v1", file([job("bad", %{"timezone" => "Mars/Olympus"}), job("ok")]))

      assert [{"bad", reason}] = report.refused
      assert reason =~ "time zone"
      assert Map.keys(crons(p)) == ["ok"]
    end

    test "a refused entry does not delete an existing file cron of that name", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      {:ok, report} = deploy!(p, "v2", file([job("cleanup", %{"timezone" => "Mars/Olympus"})]))
      assert [{"cleanup", _}] = report.refused
      assert report.deleted == []
      assert %{timezone: "Etc/UTC"} = crons(p)["cleanup"]
    end

    test "rolling back to a version without a file removes the file-managed crons", %{project: p} do
      artifact!(p, "v0", nil)
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      desire!(p, "v0")
      assert {:ok, %{deleted: ["cleanup"]}} = FileSync.sync(p.id)
      assert crons(p) == %{}
    end

    test "does nothing when the desired artifact is unknown (never deletes on missing data)", %{
      project: p
    } do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      desire!(p, "not-registered")
      assert {:ok, %{skipped: reason}} = FileSync.sync(p.id)
      assert reason =~ "artifact"
      assert Map.keys(crons(p)) == ["cleanup"]
    end

    test "does nothing without an intent", %{project: p} do
      assert {:ok, %{skipped: _}} = FileSync.sync(p.id)
    end
  end

  describe "the trigger" do
    setup do
      Application.put_env(:ops_center, :cron_file_sync_on_intent, true)
      on_exit(fn -> Application.put_env(:ops_center, :cron_file_sync_on_intent, false) end)
    end

    test "changing desired_version enqueues a sync of that project", %{project: p} do
      artifact!(p, "v1", file([job("cleanup")]))
      desire!(p, "v1")
      assert_enqueued(worker: CronFileSync, args: %{"project_id" => p.id})
    end

    test "an intent update that keeps the version enqueues nothing", %{project: p} do
      desire!(p, "v1")
      OpsCenter.Repo.delete_all(Oban.Job)

      {:ok, i} = ProjectIntent.for_project(p.id, authorize?: false)
      i |> Ash.Changeset.for_update(:update, %{paused: true}, authorize?: false) |> Ash.update!()
      refute_enqueued(worker: CronFileSync)
    end

    test "the worker runs the sync", %{project: p} do
      artifact!(p, "v1", file([job("cleanup")]))
      desire!(p, "v1")
      assert :ok = perform_job(CronFileSync, %{"project_id" => p.id})
      assert Map.keys(crons(p)) == ["cleanup"]
    end
  end

  describe "operator surface" do
    setup %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      %{admin: Factory.create!(:admin)}
    end

    defp run(action, params, actor) do
      CronControl
      |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
      |> Ash.run_action()
    end

    test "set_cron on a file-managed cron is refused, pointing at the file", %{
      project: p,
      admin: a
    } do
      assert {:error, err} =
               run(
                 :set_cron,
                 %{
                   project: p.slug,
                   name: "cleanup",
                   schedule: "0 * * * *",
                   path: "/api/cron/cleanup"
                 },
                 a
               )

      assert Exception.message(err) =~ ".opscenter/cron.yml"
      assert crons(p)["cleanup"].schedule == "*/10 * * * *"
    end

    test "delete_cron on a file-managed cron is refused", %{project: p, admin: a} do
      assert {:error, err} = run(:delete_cron, %{project: p.slug, cron: "cleanup"}, a)
      assert Exception.message(err) =~ ".opscenter/cron.yml"
      assert Map.has_key?(crons(p), "cleanup")
    end

    test "pause, resume and run-now stay allowed", %{project: p, admin: a} do
      assert {:ok, _} = run(:pause_cron, %{project: p.slug, cron: "cleanup"}, a)
      assert crons(p)["cleanup"].paused
      assert {:ok, _} = run(:resume_cron, %{project: p.slug, cron: "cleanup"}, a)
      assert {:ok, _} = run(:run_cron_now, %{project: p.slug, cron: "cleanup"}, a)
    end

    test "list_crons marks file-managed crons", %{project: p, admin: a} do
      assert {:ok, out} = run(:list_crons, %{project: p.slug}, a)
      assert out =~ "file"
    end
  end

  describe "drift/0" do
    test "lists a refused clash", %{project: p} do
      cron!(p, %{name: "cleanup", path: "/api/cron/manual"})
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))

      assert [%{project: slug, cron: "cleanup", issue: :refused, detail: detail}] =
               FileSync.drift()

      assert slug == p.slug
      assert detail =~ "manual"
    end

    test "lists entries the desired version declares but the DB lacks (sync not run yet)", %{
      project: p
    } do
      artifact!(p, "v1", file([job("cleanup")]))
      desire!(p, "v1")
      assert [%{cron: "cleanup", issue: :missing}] = FileSync.drift()
    end

    test "lists file-managed rows the desired version no longer declares", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      artifact!(p, "v2", file([]))
      desire!(p, "v2")
      assert [%{cron: "cleanup", issue: :extra}] = FileSync.drift()
    end

    test "lists rows that differ from the file", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      artifact!(p, "v2", file([job("cleanup", %{"schedule" => "0 * * * *"})]))
      desire!(p, "v2")
      assert [%{cron: "cleanup", issue: :changed, detail: detail}] = FileSync.drift()
      assert detail =~ "schedule"
    end

    test "is empty when the DB matches the file", %{project: p} do
      {:ok, _} = deploy!(p, "v1", file([job("cleanup")]))
      assert FileSync.drift() == []
    end
  end
end

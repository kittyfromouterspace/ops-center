defmodule OpsCenter.Maintenance.QuietWindowTest do
  @moduledoc "B-3044: what a reboot would kill must finish first — coded, per host."
  use ExUnit.Case, async: true

  alias OpsCenter.Maintenance.QuietWindow

  describe "decide/2" do
    test "a quiet host" do
      assert QuietWindow.decide(%{
               builds: 0,
               unconverged: [],
               ops_jobs: [],
               tenant_jobs: [],
               tenant_errors: []
             }) == :ok
    end

    test "each blocker, first one wins in order: build, deploy, backup, tenant" do
      job = %{
        project: "example_app",
        worker: "ExampleApp.Ingestion.Workers.ReparseRunFilesWorker",
        running_s: 9000
      }

      backup = %{project: "ops_center", worker: "OpsCenter.Jobs.DatabaseBackup", running_s: 600}

      assert {:wait, "build_in_flight", _} = QuietWindow.decide(%{builds: 1, tenant_jobs: [job]})

      assert {:wait, "deploy_in_flight", "not converged on the host: blog/default"} =
               QuietWindow.decide(%{
                 unconverged: [%{project: "blog", placement: "default"}],
                 tenant_jobs: [job]
               })

      assert {:wait, "backup_in_flight", _} =
               QuietWindow.decide(%{ops_jobs: [backup], tenant_jobs: [job]}, patroni_member: true)

      assert {:wait, "tenant_job_running", detail} = QuietWindow.decide(%{tenant_jobs: [job]})
      assert detail =~ "example_app ReparseRunFilesWorker (150 min)"
    end

    test "a backup only blocks a Patroni voter" do
      backup = %{project: "ops_center", worker: "OpsCenter.Jobs.DatabaseBackup", running_s: 600}
      assert QuietWindow.decide(%{ops_jobs: [backup]}, patroni_member: false) == :ok
    end

    test "a tenant DB that cannot be read while its VMs are on the host is NOT quiet" do
      assert {:wait, "tenant_jobs_unreadable", _} =
               QuietWindow.decide(%{
                 tenant_errors: [%{project: "example_app", error: ":query_failed"}]
               })
    end
  end

  describe "classify/3 — the 2026-11-24 shape (example_app on server4's ingest VM)" do
    @rows [
      [
        "ExampleApp.Ingestion.Workers.ReparseRunFilesWorker",
        "example_app_267ec57d3f04@172.20.4.171",
        9000
      ],
      [
        "ExampleApp.Ingestion.Workers.DownloadFileWorker",
        "example_app_267ec57d3f04@172.20.5.20",
        600
      ],
      ["ExampleApp.Cron.Tick", "example_app_267ec57d3f04@172.20.4.171", 3],
      ["ExampleApp.Stale", "example_app_267ec57d3f04@172.20.4.171", 4 * 24 * 3600]
    ]

    test "only jobs on THIS host's VMs, running >= 60 s, count; > 24 h is an orphan" do
      {live, orphans} = QuietWindow.classify(@rows, ["172.20.4.171"], "example_app")

      assert Enum.map(live, & &1.worker) == ["ExampleApp.Ingestion.Workers.ReparseRunFilesWorker"]
      assert Enum.map(orphans, & &1.worker) == ["ExampleApp.Stale"]
    end

    test "an IP prefix never matches another VM (172.20.4.17 is not .171)" do
      assert {[], []} = QuietWindow.classify(@rows, ["172.20.4.17"], "example_app")
    end
  end
end

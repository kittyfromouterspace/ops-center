defmodule OpsCenter.Domain.CronTest do
  @moduledoc "B-21: the cron spec is validated on the way in; set_cron upserts by name."
  use OpsCenter.DataCase, async: true

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.Cron

  setup do
    %{project: project!()}
  end

  defp attempt(project, attrs) do
    Cron.upsert(
      Map.merge(
        %{project_id: project.id, name: "job", schedule: "*/5 * * * *", path: "/api/cron/x"},
        attrs
      ),
      authorize?: false
    )
  end

  test "defaults", %{project: p} do
    assert {:ok, c} = attempt(p, %{})

    assert %{
             timezone: "Etc/UTC",
             kind: :http,
             method: :post,
             overlap: :skip,
             catch_up: :none,
             public: false
           } = c

    assert %{auth_header: "authorization", timeout_s: 60, retry: false, paused: false} = c
  end

  test "upsert by (project, name) changes the spec, keeps the row", %{project: p} do
    {:ok, a} = attempt(p, %{})
    {:ok, b} = attempt(p, %{schedule: "0 3 * * *", timezone: "Europe/Rome"})
    assert a.id == b.id
    assert b.schedule == "0 3 * * *"
  end

  test "refuses a bad schedule, zone, path, name, secret_env and header", %{project: p} do
    assert {:error, _} = attempt(p, %{schedule: "sometimes"})
    assert {:error, _} = attempt(p, %{schedule: "@reboot"})
    assert {:error, _} = attempt(p, %{timezone: "Mars/Olympus"})
    assert {:error, _} = attempt(p, %{path: "https://evil.example/x"})
    assert {:error, _} = attempt(p, %{path: "api/cron/x"})
    assert {:error, _} = attempt(p, %{path: "/api/cron x"})
    assert {:error, _} = attempt(p, %{name: "Bad Name"})
    assert {:error, _} = attempt(p, %{secret_env: "cron-secret"})
    assert {:error, _} = attempt(p, %{auth_header: "x: y"})
    assert {:error, _} = attempt(p, %{timeout_s: 0})
    assert {:error, _} = attempt(p, %{timeout_s: 7200})
  end

  test "deleting a project deletes its crons", %{project: p} do
    {:ok, c} = attempt(p, %{})
    Ash.destroy!(p, authorize?: false)
    assert {:error, _} = Ash.get(Cron, c.id, authorize?: false)
  end
end

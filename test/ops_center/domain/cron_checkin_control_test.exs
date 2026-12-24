defmodule OpsCenter.Domain.CronCheckinControlTest do
  @moduledoc """
  B-42: check-in crons (kind C) on the operator surface, the scheduler and the
  edge. The app runs the job; OpsCenter only watches.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronControl
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.HAProxyConfigSync
  alias OpsCenter.Jobs.CronRunner
  alias OpsCenter.Jobs.CronTick

  require Ash.Query

  setup do
    %{admin: Factory.create!(:admin), project: project!(%{domain: "app.example.org"})}
  end

  defp run(action, params, actor) do
    CronControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp backdate!(cron, at) do
    OpsCenter.Repo.query!("UPDATE crons SET inserted_at = $1 WHERE id = $2", [
      at,
      Ecto.UUID.dump!(cron.id)
    ])

    Ash.get!(Cron, cron.id, authorize?: false)
  end

  test "set_cron declares a check-in cron without a path", %{admin: a, project: p} do
    assert {:ok, msg} =
             run(
               :set_cron,
               %{
                 project: p.slug,
                 name: "nightly-export",
                 kind: "checkin",
                 schedule: "0 3 * * *",
                 grace_s: 1800
               },
               a
             )

    assert msg =~ "check-in"
    assert msg =~ "/api/internal/crons/nightly-export/checkin"
    refute msg =~ "WARNING"

    c =
      Cron
      |> Ash.Query.filter(project_id == ^p.id and name == "nightly-export")
      |> Ash.read_one!(authorize?: false)

    assert %{kind: :checkin, path: nil, grace_s: 1800} = c
  end

  test "an http cron still needs a path", %{admin: a, project: p} do
    assert {:error, e} = run(:set_cron, %{project: p.slug, name: "web", schedule: "* * * * *"}, a)
    assert inspect(e) =~ "path"
  end

  test "run_cron_now refuses a check-in cron", %{admin: a, project: p} do
    c = cron!(p, %{kind: :checkin, path: nil})
    assert {:error, e} = run(:run_cron_now, %{project: p.slug, cron: c.name}, a)
    assert inspect(e) =~ "check-in"
    refute_enqueued(worker: CronRunner)
  end

  test "list_crons shows a check-in cron with its grace", %{admin: a, project: p} do
    cron!(p, %{name: "export", kind: :checkin, path: nil, grace_s: 600})
    assert {:ok, out} = run(:list_crons, %{project: p.slug}, a)
    assert out =~ "export: check-in"
    assert out =~ "grace 600s"
  end

  test "the tick never runs a check-in cron, and advances its cursor", %{project: p} do
    c =
      p
      |> cron!(%{kind: :checkin, path: nil, schedule: "*/10 * * * *"})
      |> backdate!(~U[2026-12-23 09:00:00Z])

    CronTick.tick(~U[2026-12-23 10:20:05Z])
    CronTick.tick(~U[2026-12-23 12:00:05Z])

    refute_enqueued(worker: CronRunner)
    assert CronRun |> Ash.Query.filter(cron_id == ^c.id) |> Ash.read!(authorize?: false) == []
    assert Ash.get!(Cron, c.id, authorize?: false).last_slot_at == ~U[2026-12-23 12:00:00.000000Z]
  end

  test "the edge deny map skips check-in crons and reports nothing undeniable", %{project: p} do
    cron!(p, %{name: "web", path: "/api/cron/web"})
    cron!(p, %{name: "export", kind: :checkin, path: nil})

    assert {:ok, pairs, []} = HAProxyConfigSync.cron_deny_plan()
    values = Enum.map(pairs, &elem(&1, 1))
    assert "cron:#{p.slug}/web" in values
    refute "cron:#{p.slug}/export" in values
  end
end

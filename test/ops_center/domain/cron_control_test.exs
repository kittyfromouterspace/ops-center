defmodule OpsCenter.Domain.CronControlTest do
  @moduledoc """
  B-21: the MCP surface for project crons. MCP/UI is the source of truth
  (owner decision 2026-12-23). Admin only; every change writes a typed
  OperatorAction row (MCP's own call log keeps argument keys only).
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronControl
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CronRunner

  require Ash.Query

  setup do
    %{admin: Factory.create!(:admin), user: Factory.create!(:user), project: project!()}
  end

  defp run(action, params, actor) do
    CronControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp audit(project) do
    OperatorAction |> Ash.Query.filter(project_id == ^project.id) |> Ash.read!(authorize?: false)
  end

  defp cron_named(project, name) do
    Cron
    |> Ash.Query.filter(project_id == ^project.id and name == ^name)
    |> Ash.read_one!(authorize?: false)
  end

  test "set_cron creates, then updates by name; audited", %{admin: a, project: p} do
    assert {:ok, msg} =
             run(
               :set_cron,
               %{
                 project: p.slug,
                 name: "cleanup",
                 schedule: "*/10 * * * *",
                 path: "/api/cron/cleanup"
               },
               a
             )

    assert msg =~ "cleanup"
    assert msg =~ "next run"
    assert %{schedule: "*/10 * * * *", public: false} = cron_named(p, "cleanup")

    assert {:ok, _} =
             run(
               :set_cron,
               %{
                 project: p.slug,
                 name: "cleanup",
                 schedule: "0 3 * * *",
                 path: "/api/cron/cleanup",
                 timezone: "Europe/Rome"
               },
               a
             )

    assert %{schedule: "0 3 * * *", timezone: "Europe/Rome"} = cron_named(p, "cleanup")
    assert [%{action_type: :cron_set, outcome: :ok}, %{action_type: :cron_set}] = audit(p)
  end

  test "set_cron keeps unspecified optional fields on update", %{admin: a, project: p} do
    {:ok, _} =
      run(
        :set_cron,
        %{
          project: p.slug,
          name: "j",
          schedule: "* * * * *",
          path: "/x",
          timeout_s: 300,
          catch_up: "latest"
        },
        a
      )

    {:ok, _} =
      run(:set_cron, %{project: p.slug, name: "j", schedule: "*/2 * * * *", path: "/x"}, a)

    assert %{timeout_s: 300, catch_up: :latest, schedule: "*/2 * * * *"} = cron_named(p, "j")
  end

  test "set_cron sets alert_on_skip, keeps it on partial updates, and list_crons flags it", %{
    admin: a,
    project: p
  } do
    {:ok, _} =
      run(:set_cron, %{project: p.slug, name: "j", schedule: "* * * * *", path: "/x"}, a)

    assert %{alert_on_skip: true} = cron_named(p, "j")

    {:ok, _} =
      run(
        :set_cron,
        %{project: p.slug, name: "j", schedule: "* * * * *", path: "/x", alert_on_skip: false},
        a
      )

    assert %{alert_on_skip: false} = cron_named(p, "j")

    {:ok, _} =
      run(:set_cron, %{project: p.slug, name: "j", schedule: "*/5 * * * *", path: "/x"}, a)

    assert %{alert_on_skip: false, schedule: "*/5 * * * *"} = cron_named(p, "j")

    assert {:ok, out} = run(:list_crons, %{project: p.slug}, a)
    assert out =~ "skips quiet"
  end

  test "set_cron can turn a public cron back to non-public (false is a value, not 'unset')", %{
    admin: a,
    project: p
  } do
    base = %{project: p.slug, name: "j", schedule: "* * * * *", path: "/x"}
    {:ok, _} = run(:set_cron, Map.merge(base, %{public: true, retry: true}), a)
    assert %{public: true, retry: true} = cron_named(p, "j")

    {:ok, _} = run(:set_cron, Map.merge(base, %{public: false, retry: false}), a)
    assert %{public: false, retry: false} = cron_named(p, "j")
  end

  test "set_cron refuses an invalid spec with the reason", %{admin: a, project: p} do
    assert {:error, err} =
             run(:set_cron, %{project: p.slug, name: "j", schedule: "often", path: "/x"}, a)

    assert inspect(err) =~ "schedule"
    assert cron_named(p, "j") == nil
  end

  test "set_cron warns when secret_env names no active binding, and accepts one that exists", %{
    admin: a,
    project: p
  } do
    assert {:ok, msg} =
             run(
               :set_cron,
               %{
                 project: p.slug,
                 name: "j",
                 schedule: "* * * * *",
                 path: "/x",
                 secret_env: "CRON_SECRET"
               },
               a
             )

    assert msg =~ "no active binding CRON_SECRET"

    _ = trigger_secret!(p)

    assert {:ok, msg} =
             run(
               :set_cron,
               %{
                 project: p.slug,
                 name: "j",
                 schedule: "* * * * *",
                 path: "/x",
                 secret_env: "CRON_SECRET"
               },
               a
             )

    refute msg =~ "no active binding"
  end

  # B-21 review: the edge rule needs a deny key; a non-public cron that can't
  # have one would be silently public, so it is refused.
  test "set_cron refuses a non-public cron whose path can't be denied at the edge", %{
    admin: a,
    project: p
  } do
    assert {:error, err} =
             run(
               :set_cron,
               %{project: p.slug, name: "j", schedule: "* * * * *", path: "/api/a%20b"},
               a
             )

    assert inspect(err) =~ "edge"
    assert cron_named(p, "j") == nil

    assert {:ok, _} =
             run(
               :set_cron,
               %{
                 project: p.slug,
                 name: "j",
                 schedule: "* * * * *",
                 path: "/api/a%20b",
                 public: true
               },
               a
             )
  end

  test "set_cron accepts a path with a query string", %{admin: a, project: p} do
    assert {:ok, _} =
             run(
               :set_cron,
               %{project: p.slug, name: "q", schedule: "* * * * *", path: "/api/cron/q?n=5"},
               a
             )
  end

  # B-21 review: the edge does not normalise /../, so the trigger secret is the
  # real control; a non-public cron without one gets a warning.
  test "set_cron warns when a non-public cron has no secret_env", %{admin: a, project: p} do
    assert {:ok, msg} =
             run(:set_cron, %{project: p.slug, name: "n", schedule: "* * * * *", path: "/x"}, a)

    assert msg =~ "WARNING"
    assert msg =~ "secret_env"

    assert {:ok, msg} =
             run(
               :set_cron,
               %{project: p.slug, name: "o", schedule: "* * * * *", path: "/y", public: true},
               a
             )

    refute msg =~ "secret_env"
  end

  test "an unknown project is refused", %{admin: a} do
    assert {:error, err} =
             run(:set_cron, %{project: "nope", name: "j", schedule: "* * * * *", path: "/x"}, a)

    assert inspect(err) =~ "nope"
  end

  test "non-admins cannot change crons", %{user: u, project: p} do
    assert {:error, %Ash.Error.Forbidden{}} =
             run(:set_cron, %{project: p.slug, name: "j", schedule: "* * * * *", path: "/x"}, u)
  end

  test "list_crons shows schedule, next run and the last run", %{admin: a, project: p} do
    cron = cron!(p, %{name: "nightly", schedule: "0 3 * * *", timezone: "Europe/Rome"})

    CronRun.start!(
      %{
        cron_id: cron.id,
        project_id: p.id,
        slot_at: ~U[2026-12-23 02:00:00Z],
        status: :failed,
        started_at: ~U[2026-12-23 02:00:01Z]
      },
      authorize?: false
    )

    assert {:ok, out} = run(:list_crons, %{project: p.slug}, a)
    assert out =~ "nightly"
    assert out =~ "0 3 * * * Europe/Rome"
    assert out =~ "next"
    assert out =~ "failed"
  end

  test "cron_runs lists recent runs newest first", %{admin: a, project: p} do
    cron = cron!(p, %{name: "j"})

    for {slot, status} <- [
          {~U[2026-12-23 10:00:00Z], :succeeded},
          {~U[2026-12-23 10:10:00Z], :timeout}
        ] do
      CronRun.start!(
        %{cron_id: cron.id, project_id: p.id, slot_at: slot, status: status, started_at: slot},
        authorize?: false
      )
    end

    assert {:ok, out} = run(:cron_runs, %{project: p.slug, cron: "j"}, a)
    [first | _] = out |> String.split("\n") |> Enum.filter(&(&1 =~ "2026-12-23"))
    assert first =~ "timeout"
  end

  test "run_cron_now enqueues a manual run; audited", %{admin: a, project: p} do
    cron = cron!(p, %{name: "j"})
    assert {:ok, msg} = run(:run_cron_now, %{project: p.slug, cron: "j"}, a)
    assert msg =~ "queued"
    assert_enqueued(worker: CronRunner, args: %{"cron_id" => cron.id, "trigger" => "manual"})
    assert [%{action_type: :cron_run_now}] = audit(p)
  end

  test "pause and resume", %{admin: a, project: p} do
    cron!(p, %{name: "j"})
    assert {:ok, _} = run(:pause_cron, %{project: p.slug, cron: "j"}, a)
    assert cron_named(p, "j").paused
    assert {:ok, _} = run(:resume_cron, %{project: p.slug, cron: "j"}, a)
    refute cron_named(p, "j").paused
    actions = p |> audit() |> Enum.map(& &1.action_type) |> Enum.sort()

    assert actions == [:cron_pause, :cron_resume]
  end

  test "delete_cron removes it and its runs; audited", %{admin: a, project: p} do
    cron!(p, %{name: "j"})
    assert {:ok, _} = run(:delete_cron, %{project: p.slug, cron: "j"}, a)
    assert cron_named(p, "j") == nil
    assert [%{action_type: :cron_delete}] = audit(p)
  end

  test "an unknown cron name is refused with the known names", %{admin: a, project: p} do
    cron!(p, %{name: "cleanup"})
    assert {:error, err} = run(:pause_cron, %{project: p.slug, cron: "clenaup"}, a)
    assert inspect(err) =~ "cleanup"
  end

  # B-5396: the refusal used to carry Ash's whole error dump, stack trace
  # included, into the mission page and the MCP reply.
  test "an invalid schedule is refused in one plain line", %{admin: a, project: p} do
    assert {:error, error} =
             run(
               :set_cron,
               %{project: p.slug, name: "bad", schedule: "often", path: "/api/cron/x"},
               a
             )

    assert %Ash.Error.Unknown{errors: [%{error: message}]} = error

    assert message =~ ~s(set_cron refused: invalid schedule "often")
    refute message =~ "Bread Crumbs"
    refute message =~ "Invalid Error"
    refute message =~ "lib/"
    refute message =~ "\n"
    assert cron_named(p, "bad") == nil
  end
end

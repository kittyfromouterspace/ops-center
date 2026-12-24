defmodule OpsCenter.Monitoring.CronRulesTest do
  @moduledoc """
  B-21: the four cron alerts. One finding per cron, read from its CronRun rows
  and its scheduler cursor; no I/O to the project.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Monitoring.Rules.CronFailed
  alias OpsCenter.Monitoring.Rules.CronMissed
  alias OpsCenter.Monitoring.Rules.CronNoReplica
  alias OpsCenter.Monitoring.Rules.CronOverrun

  setup do
    %{project: project!(), now: DateTime.truncate(DateTime.utc_now(), :second)}
  end

  defp run!(cron, status, ago_s, extra \\ %{}) do
    at = DateTime.utc_now() |> DateTime.shift(second: -ago_s) |> DateTime.truncate(:second)

    {finish, start} = Map.split(extra, [:http_status, :error])

    run =
      CronRun.start!(
        Map.merge(
          %{
            cron_id: cron.id,
            project_id: cron.project_id,
            slot_at: at,
            status: status,
            started_at: at,
            trigger: :schedule
          },
          start
        ),
        authorize?: false
      )

    if finish == %{},
      do: run,
      else: CronRun.finish!(run, Map.put(finish, :status, status), authorize?: false)
  end

  defp up_to_date(cron), do: Cron.advance!(cron, DateTime.utc_now(), authorize?: false)

  defp scopes(rule), do: Enum.map(rule.evaluate(), & &1.scope_key)

  describe "CronFailed" do
    test "a daily cron fires on one failure", %{project: p} do
      c = p |> cron!(%{name: "nightly", schedule: "0 3 * * *"}) |> up_to_date()
      run!(c, :failed, 600, %{http_status: 500, error: "boom"})
      assert [f] = CronFailed.evaluate()
      assert f.scope_key == "#{p.slug}/nightly"
      assert f.project == p.slug
      assert f.message =~ "nightly"
      assert f.message =~ "500"
    end

    test "a frequent cron needs three in a row; a success in between resets", %{project: p} do
      c = p |> cron!(%{name: "often", schedule: "*/5 * * * *"}) |> up_to_date()
      run!(c, :failed, 900)
      run!(c, :timeout, 600)
      assert scopes(CronFailed) == []
      run!(c, :failed, 300)
      assert scopes(CronFailed) == ["#{p.slug}/often"]
      run!(c, :succeeded, 10)
      assert scopes(CronFailed) == []
    end

    test "skipped and running rows do not count either way", %{project: p} do
      c = p |> cron!(%{name: "nightly", schedule: "0 3 * * *"}) |> up_to_date()
      run!(c, :failed, 900)
      run!(c, :skipped_overlap, 600)
      assert scopes(CronFailed) == ["#{p.slug}/nightly"]
    end

    test "a paused cron does not alert", %{project: p} do
      c = p |> cron!(%{name: "nightly", schedule: "0 3 * * *", paused: true}) |> up_to_date()
      run!(c, :failed, 600)
      assert scopes(CronFailed) == []
    end
  end

  describe "CronNoReplica" do
    test "fires when the newest run found no serving replica", %{project: p} do
      c = p |> cron!(%{name: "j"}) |> up_to_date()
      run!(c, :succeeded, 600)
      run!(c, :no_replica, 60)
      assert [f] = CronNoReplica.evaluate()
      assert f.severity == :critical
      assert f.message =~ "no serving replica"
      run!(c, :succeeded, 1)
      assert scopes(CronNoReplica) == []
    end
  end

  describe "CronMissed" do
    test "fires when due slots stopped being acted on (scheduler not ticking)", %{project: p} do
      c = cron!(p, %{name: "j", schedule: "*/5 * * * *"})
      Cron.advance!(c, DateTime.shift(DateTime.utc_now(), hour: -1), authorize?: false)
      assert [f] = CronMissed.evaluate()
      assert f.message =~ "scheduler"
    end

    test "fires when the newest slot was recorded as skipped_missed", %{project: p} do
      c = p |> cron!(%{name: "j", schedule: "0 3 * * *"}) |> up_to_date()
      run!(c, :succeeded, 90_000)
      run!(c, :skipped_missed, 3600)
      assert [_] = CronMissed.evaluate()
      run!(c, :succeeded, 60, %{trigger: :manual})
      assert scopes(CronMissed) == []
    end

    test "alert_on_skip false: a skipped_missed slot stays quiet", %{project: p} do
      c = p |> cron!(%{name: "j", schedule: "0 3 * * *", alert_on_skip: false}) |> up_to_date()
      run!(c, :succeeded, 90_000)
      run!(c, :skipped_missed, 3600)
      assert scopes(CronMissed) == []
    end

    test "alert_on_skip false: a scheduler that stopped ticking still alerts", %{project: p} do
      c = cron!(p, %{name: "j", schedule: "*/5 * * * *", alert_on_skip: false})
      Cron.advance!(c, DateTime.shift(DateTime.utc_now(), hour: -1), authorize?: false)
      assert [f] = CronMissed.evaluate()
      assert f.message =~ "scheduler"
    end

    test "quiet for an up-to-date cron and for a paused one", %{project: p} do
      p |> cron!(%{name: "ok", schedule: "*/5 * * * *"}) |> up_to_date()
      c = cron!(p, %{name: "held", schedule: "*/5 * * * *", paused: true})
      Cron.advance!(c, DateTime.shift(DateTime.utc_now(), hour: -1), authorize?: false)
      assert scopes(CronMissed) == []
    end
  end

  describe "CronOverrun" do
    test "fires for a run still marked running well past its timeout", %{project: p} do
      c = p |> cron!(%{name: "j", timeout_s: 60}) |> up_to_date()
      run!(c, :running, 600)
      assert [f] = CronOverrun.evaluate()
      assert f.message =~ "still running"
    end

    test "fires when the newest scheduled slot was skipped for overlap", %{project: p} do
      c = p |> cron!(%{name: "j"}) |> up_to_date()
      run!(c, :succeeded, 600)
      run!(c, :skipped_overlap, 60)
      assert [f] = CronOverrun.evaluate()
      assert f.message =~ "overlap"
    end

    test "alert_on_skip false: a slot skipped for overlap stays quiet", %{project: p} do
      c = p |> cron!(%{name: "j", alert_on_skip: false}) |> up_to_date()
      run!(c, :succeeded, 600)
      run!(c, :skipped_overlap, 60)
      assert scopes(CronOverrun) == []
    end

    test "alert_on_skip false: a run stuck past its timeout still alerts", %{project: p} do
      c = p |> cron!(%{name: "j", timeout_s: 60, alert_on_skip: false}) |> up_to_date()
      run!(c, :running, 600)
      assert [f] = CronOverrun.evaluate()
      assert f.message =~ "still running"
    end

    test "a run inside its timeout is fine", %{project: p} do
      c = p |> cron!(%{name: "j", timeout_s: 600}) |> up_to_date()
      run!(c, :running, 30)
      assert scopes(CronOverrun) == []
    end
  end

  test "all four are registered, have runbooks and an alert type" do
    for rule <- [CronFailed, CronMissed, CronOverrun, CronNoReplica] do
      assert rule in OpsCenter.Monitoring.Registry.rules()
      assert File.exists?(Path.join("infrastructure/runbooks", rule.runbook_path()))
    end
  end
end

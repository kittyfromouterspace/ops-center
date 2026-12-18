defmodule OpsCenter.Monitoring.Rules.EnvBuildFailingTest do
  @moduledoc """
  B-1613 — a project whose env cannot be built is a finding (the actuator would
  silently keep the stale env file), and ops_center without DATABASE_URL is one
  too (the next env write would boot the control plane with no database).
  """
  # async: false (B-3051): two tests set/delete the same global budget key; run
  # concurrently, one test's 10 s budget leaked into the 1 ms test.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Factory
  alias OpsCenter.Monitoring.Rules.EnvBuildFailing

  test "a healthy project yields nothing" do
    p =
      Factory.create!(:project, %{
        slug: "ebf-#{System.unique_integer([:positive])}",
        target_servers: ["server4"]
      })

    assert EnvBuildFailing.check(p) == []
  end

  test "an env that fails the per-pair guard is a critical finding" do
    p =
      Factory.create!(:project, %{
        slug: "ebf-#{System.unique_integer([:positive])}",
        target_servers: ["server4"],
        config: %{"BAD-KEY" => "x"}
      })

    assert [%{severity: :critical, scope_key: slug, message: msg}] = EnvBuildFailing.check(p)
    assert slug == p.slug
    assert msg =~ "env build fails"
  end

  test "ops_center without DATABASE_URL is a finding" do
    p = Factory.create!(:project, %{slug: "ops_center", target_servers: ["server4"]})
    assert [%{message: msg}] = EnvBuildFailing.check(p)
    assert msg =~ "NO DATABASE_URL"
  end

  # 2026-11-20 rule_evaluate_timeout: the sequential double-build
  # implementation let one slow/hanging env build eat the whole per-rule
  # budget and get the rule killed — a blind spot with no signal about WHICH
  # project hung. With a per-project budget, a hung build becomes a critical
  # finding naming the project instead.
  test "a build exceeding the per-project budget is a timeout finding naming the project" do
    Application.put_env(:ops_center, :env_build_failing_check_timeout_ms, 1)
    # B-3051: a build that is GUARANTEED to outlast the 1 ms budget. Relying on a
    # real env build being slower than 1 ms made this fail ~10-30% of runs.
    Application.put_env(:ops_center, :env_build_failing_check_mf, {__MODULE__, :slow_check})

    on_exit(fn ->
      Application.delete_env(:ops_center, :env_build_failing_check_timeout_ms)
      Application.delete_env(:ops_center, :env_build_failing_check_mf)
    end)

    p1 =
      Factory.create!(:project, %{
        slug: "ebf-hang-#{System.unique_integer([:positive])}",
        target_servers: ["server4"]
      })

    p2 =
      Factory.create!(:project, %{
        slug: "ebf-hang2-#{System.unique_integer([:positive])}",
        target_servers: ["server4"]
      })

    findings = EnvBuildFailing.evaluate()
    scope_keys = Enum.map(findings, & &1.scope_key)

    # Every project's build was killed at the 1ms budget and reported.
    assert p1.slug in scope_keys
    assert p2.slug in scope_keys

    Enum.each(findings, fn f ->
      assert f.severity == :critical
      assert f.metadata["timeout_ms"] == 1
      assert f.message =~ "HANGS"
    end)
  end

  test "a healthy evaluation with a generous budget yields no timeout findings" do
    Application.put_env(:ops_center, :env_build_failing_check_timeout_ms, 10_000)

    on_exit(fn -> Application.delete_env(:ops_center, :env_build_failing_check_timeout_ms) end)

    Factory.create!(:project, %{
      slug: "ebf-ok-#{System.unique_integer([:positive])}",
      target_servers: ["server4"]
    })

    # Non-ops_center healthy projects yield nothing (the ops_center
    # DATABASE_URL check is covered above; other tests in this suite may
    # create ops_center projects, so filter to this project's slug).
    findings = EnvBuildFailing.evaluate()
    refute Enum.any?(findings, fn f -> f.message =~ "HANGS" end)
  end

  @doc false
  def slow_check(_project) do
    Process.sleep(200)
    []
  end
end

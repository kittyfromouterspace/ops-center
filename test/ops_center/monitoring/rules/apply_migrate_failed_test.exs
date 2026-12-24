defmodule OpsCenter.Monitoring.Rules.ApplyMigrateFailedTest do
  @moduledoc "B-8: an in-place restart that failed in migrate/restart is an alert, with its redacted tail."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.ApplyMigrateFailed, as: Rule

  @now ~U[2026-12-24 12:00:00Z]
  @names %{"s1" => "server1"}
  @slugs %{"p1" => "example_app"}

  defp row(attrs) do
    Map.merge(
      %{
        project_id: "p1",
        server_id: "s1",
        placement_name: "default",
        decision: :apply_config,
        actuator_outcome: :failed,
        actuator_error: ~s({:migrate_failed, "ERROR 42P07 relation \\"users\\" already exists"}),
        inserted_at: DateTime.shift(@now, minute: -2)
      },
      Map.new(attrs)
    )
  end

  test "a recent failed migrate fires with the error tail" do
    assert [finding] = Rule.findings([row([])], @names, @slugs)
    assert finding.scope_key == "server1/example_app/default"
    assert finding.message =~ "example_app on server1"
    assert finding.message =~ "relation"
    assert finding.metadata["kind"] == "migrate_failed"
  end

  test "a later successful apply_config clears it" do
    ok =
      row(
        actuator_outcome: :ok,
        actuator_error: nil,
        inserted_at: DateTime.shift(@now, minute: -1)
      )

    assert Rule.findings([row([]), ok], @names, @slugs) == []
  end

  test "other failures don't fire" do
    assert Rule.findings([row(actuator_error: ":timeout")], @names, @slugs) == []
  end

  test "credentials in the tail are masked" do
    err =
      ~s({:migrate_failed, "could not connect to postgres://app:hunter2@db:5432/app password: s3cret"})

    [finding] = Rule.findings([row(actuator_error: err)], @names, @slugs)
    refute finding.message =~ "hunter2"
    refute finding.message =~ "s3cret"
    assert finding.message =~ "postgres://app:***@db"
  end

  test "the tail is bounded" do
    err = ~s({:restart_failed, "#{String.duplicate("x", 5_000)}"})
    [finding] = Rule.findings([row(actuator_error: err)], @names, @slugs)
    assert String.length(finding.message) < 1_000
    assert finding.metadata["kind"] == "restart_failed"
  end
end

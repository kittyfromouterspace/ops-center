defmodule OpsCenter.Jobs.FindingJanitorDbTest do
  @moduledoc "FindingJanitor against real rows: the SQL facts, then the ship."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Jobs.FindingJanitor
  alias OpsCenter.Planning.BacklogItem

  @now DateTime.utc_now()

  defp alert!(status, type, service, resolved_hours_ago) do
    Ash.Seed.seed!(Alert, %{
      service_name: service,
      alert_type: type,
      severity: :warning,
      status: status,
      message: "test",
      resolved_at: resolved_hours_ago && DateTime.shift(@now, hour: -resolved_hours_ago)
    })
  end

  defp finding!(number, source) do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(
        %{
          number: number,
          title: "finding #{number}",
          status: :open,
          family: "ops-agent-findings",
          source: source
        },
        authorize?: false
      )

    item
  end

  test "closes findings whose alert / dep advisories stayed clear for 24h, keeps the rest" do
    old = alert!(:resolved, :all_replicas_down, "coding_agent", 30)
    live = alert!(:active, :all_replicas_down, "example_app", nil)
    _blog_dep = alert!(:resolved, :dep_vulnerable, "blog/ash@3.33.3", 40)
    _ba_dep = alert!(:active, :dep_vulnerable, "build_agent/cowlib@2.20.0", nil)

    finding!("B-9001", "ops-agent:alert:#{old.id}")
    finding!("B-9002", "ops-agent:alert:#{live.id}")
    finding!("B-9003", "ops-agent:deps:dep-handoff-failed/blog")
    finding!("B-9004", "ops-agent:deps:dep-no-fix/build_agent")
    finding!("B-9005", "ops-agent:log_finding:something")

    verdicts = Map.new(FindingJanitor.plan(@now), fn {i, v} -> {i.number, elem_or(v)} end)

    assert verdicts["B-9001"] == :close
    assert verdicts["B-9002"] == :keep
    assert verdicts["B-9003"] == :close
    assert verdicts["B-9004"] == :keep
    assert verdicts["B-9005"] == :keep

    assert {2, _kept} = FindingJanitor.run(@now)

    statuses =
      BacklogItem
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&String.starts_with?(&1.number, "B-900"))
      |> Map.new(&{&1.number, &1.status})

    assert statuses == %{
             "B-9001" => :shipped,
             "B-9002" => :open,
             "B-9003" => :shipped,
             "B-9004" => :open,
             "B-9005" => :open
           }
  end

  test "B-2561 facts from real rows: log finding status, last activity; shadow ships nothing" do
    # The configured mode is authoritative; this test is about shadow.
    configured = Application.fetch_env!(:ops_center, :finding_janitor_mode)
    Application.put_env(:ops_center, :finding_janitor_mode, :shadow)
    on_exit(fn -> Application.put_env(:ops_center, :finding_janitor_mode, configured) end)

    {:ok, resolved} =
      OpsCenter.Domain.LogFinding.create(
        %{
          rule_name: :repeated_identical_errors,
          scope_key: "jan-test",
          severity: :warning,
          message: "x",
          evidence: %{},
          stack_context: %{},
          metadata: %{}
        },
        authorize?: false
      )

    OpsCenter.Repo.query!(
      "UPDATE log_findings SET status = 'resolved', resolved_at = $1 WHERE id = $2",
      [
        DateTime.shift(@now, hour: -30),
        Ecto.UUID.dump!(resolved.id)
      ]
    )

    lf = finding!("B-9101", "ops-agent:log_finding:#{resolved.id}")
    stale = finding!("B-9102", "ops-agent:metric:disk-#{System.unique_integer([:positive])}")
    commented = finding!("B-9103", "ops-agent:metric:mem-#{System.unique_integer([:positive])}")

    old = DateTime.shift(@now, day: -20)

    for i <- [stale, commented] do
      OpsCenter.Repo.query!("UPDATE backlog_items SET updated_at = $1 WHERE id = $2", [
        old,
        Ecto.UUID.dump!(i.id)
      ])

      OpsCenter.Repo.query!(
        "UPDATE backlog_activities SET inserted_at = $1 WHERE backlog_item_id = $2",
        [old, Ecto.UUID.dump!(i.id)]
      )
    end

    # a recent comment on one of them
    {:ok, _} = BacklogItem.comment(commented, %{summary: "still looking"}, authorize?: false)

    verdicts = Map.new(FindingJanitor.plan(@now), fn {i, v} -> {i.number, v} end)

    assert {:would_close, _} = verdicts[lf.number]
    assert {:would_close, why} = verdicts[stale.number]
    assert why =~ "Aged out"
    assert verdicts[commented.number] == :keep

    # shadow: the sweep ships none of them
    FindingJanitor.run(@now)

    assert BacklogItem
           |> Ash.read!(authorize?: false)
           |> Enum.filter(&(&1.number in ["B-9101", "B-9102"]))
           |> Enum.all?(&(&1.status == :open))
  end

  defp elem_or({:close, _}), do: :close
  defp elem_or(:keep), do: :keep
  defp elem_or({:would_close, _}), do: :would_close
end

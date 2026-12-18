defmodule OpsCenter.Monitoring.Rules.MajorVersionAvailableTest do
  @moduledoc """
  B-1071 — "minors roll, majors never do, and we do not get to forget".

  The two cases that carry the weight are `a host running no such server says
  nothing` (server7 has a psql 18 CLIENT and no server, and the first version of
  the scanner cheerfully reported a cluster that does not exist) and `a stale
  scan is not an all-clear`.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MajorVersionAvailable, as: Rule

  @now ~U[2026-09-06 12:00:00Z]
  @fresh ~U[2026-09-06 11:59:00Z]

  defp fact(major_available, opts \\ []) do
    %{
      server_name: Keyword.get(opts, :server, "server5"),
      collected_at: Keyword.get(opts, :collected_at, @fresh),
      updates: %{
        "package_scan_age_s" => Keyword.get(opts, :scan_age_s, 600),
        "major_available" => major_available
      }
    }
  end

  describe "fires when a newer major exists" do
    test "the real case: running 17, 18 available" do
      [f] = Rule.findings([fact(%{"postgresql" => %{"running" => "17", "newest" => "18"}})], @now)

      assert f.scope_key == "server5/postgresql"
      assert f.severity == :warning
      assert f.metadata["running_major"] == 17
      assert f.metadata["newest_major"] == 18
      assert f.message =~ "17"
      assert f.message =~ "18"
      # The point of the alert is the decision, not the upgrade.
      assert f.message =~ "scheduled migration" or f.message =~ "decision"
    end

    test "scoped per host so moving one host resolves only that host" do
      f =
        Rule.findings(
          [
            fact(%{"postgresql" => %{"running" => "17", "newest" => "18"}}, server: "server5"),
            fact(%{"postgresql" => %{"running" => "18", "newest" => "18"}}, server: "server4")
          ],
          @now
        )

      assert Enum.map(f, & &1.scope_key) == ["server5/postgresql"]
    end

    test "integers work as well as strings" do
      assert [_] =
               Rule.findings([fact(%{"postgresql" => %{"running" => 17, "newest" => 18}})], @now)
    end
  end

  describe "what must stay silent" do
    test "already on the newest major" do
      assert Rule.findings(
               [fact(%{"postgresql" => %{"running" => "18", "newest" => "18"}})],
               @now
             ) == []
    end

    test "a host running no such server says nothing" do
      # server7 is a build host: it has a psql 18 CLIENT and no server at all.
      # The first scanner read `psql --version` and reported "running 18" for a
      # cluster that does not exist. An empty map is the correct answer.
      assert Rule.findings([fact(%{}, server: "server7")], @now) == []
      assert Rule.findings([fact(nil, server: "server7")], @now) == []
    end

    test "a stale scan is not an all-clear" do
      # The scan runs hourly on its own timer. A scanner that died last week
      # still ships a parseable file full of numbers that were true then.
      assert Rule.findings(
               [
                 fact(%{"postgresql" => %{"running" => "17", "newest" => "18"}},
                   scan_age_s: 100_000
                 )
               ],
               @now
             ) == []
    end

    test "a missing scan age is not trusted either" do
      assert Rule.findings(
               [fact(%{"postgresql" => %{"running" => "17", "newest" => "18"}}, scan_age_s: nil)],
               @now
             ) == []
    end

    test "an unparseable side is 'cannot tell', not a migration" do
      assert Rule.findings([fact(%{"postgresql" => %{"running" => "", "newest" => "18"}})], @now) ==
               []

      assert Rule.findings([fact(%{"postgresql" => %{"newest" => "18"}})], @now) == []
    end

    test "a DOWNgrade is never reported" do
      # Newest older than running happens transiently while a repo is mid-sync.
      assert Rule.findings(
               [fact(%{"postgresql" => %{"running" => "18", "newest" => "17"}})],
               @now
             ) == []
    end

    test "a stale host_facts row is skipped" do
      assert Rule.findings(
               [
                 fact(%{"postgresql" => %{"running" => "17", "newest" => "18"}},
                   collected_at: ~U[2026-09-06 11:00:00Z]
                 )
               ],
               @now
             ) == []
    end
  end

  describe "reject_decided/2 — a recorded decision to stay" do
    test "a stay on postgresql 18 drops the finding; 19 would come back" do
      [f] = Rule.findings([fact(%{"postgresql" => %{"running" => "17", "newest" => "18"}})], @now)
      stay = [%{package_name: "postgresql", advisory_id: "major-18", project_slug: nil}]

      assert Rule.reject_decided([f], stay) == []

      [f19] =
        Rule.findings([fact(%{"postgresql" => %{"running" => "17", "newest" => "19"}})], @now)

      assert [_] = Rule.reject_decided([f19], stay)
    end
  end
end

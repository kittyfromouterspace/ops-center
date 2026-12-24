defmodule OpsCenter.Monitoring.Rules.RedisReplicationDegradedTest do
  @moduledoc "B-31: Redis without a master, with two, or with a master nobody follows."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.RedisReplicationDegraded, as: Rule

  defp master(replicas), do: {:ok, %{"role" => "master", "connected_slaves" => "#{replicas}\r"}}
  defp replica(link), do: {:ok, %{"role" => "slave\r", "master_link_status" => link}}

  test "a master with a replica that follows it: nothing to say" do
    assert Rule.findings_for(%{"server1" => master(2), "server2" => replica("up")}) == []
  end

  test "a single configured host is not replicated and not this rule's business" do
    assert Rule.findings_for(%{"server1" => master(0)}) == []
  end

  test "no master anywhere is critical" do
    assert [%{severity: :critical, scope_key: "redis-master"}] =
             Rule.findings_for(%{
               "server1" => replica("down"),
               "server2" => {:error, :econnrefused}
             })
  end

  test "two masters is critical" do
    assert [%{severity: :critical, scope_key: "redis-two-masters", message: msg} | _] =
             Rule.findings_for(%{"server1" => master(1), "server2" => master(0)})

    assert msg =~ "server1" and msg =~ "server2"
  end

  test "a master without replicas is a warning" do
    assert [%{severity: :warning, scope_key: "redis-no-replica"}] =
             Rule.findings_for(%{"server1" => master(0), "server2" => {:error, :timeout}})
  end

  test "a replica whose link is down is a warning naming it" do
    assert [%{severity: :warning, scope_key: "redis-link:server2"}] =
             Rule.findings_for(%{"server1" => master(1), "server2" => replica("down\r")})
  end

  test "nothing readable is a warning" do
    assert [%{severity: :warning, scope_key: "redis-unreadable"}] =
             Rule.findings_for(%{
               "server1" => {:error, :timeout},
               "server2" => {:error, :timeout}
             })
  end
end

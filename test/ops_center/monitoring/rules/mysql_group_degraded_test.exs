defmodule OpsCenter.Monitoring.Rules.MysqlGroupDegradedTest do
  @moduledoc "B-31: a MySQL group without a primary, or one that cannot lose another member."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MysqlGroupDegraded, as: Rule

  defp m(host, state, role), do: %{uuid: host, host: host, port: 3307, state: state, role: role}

  defp healthy, do: [m("a", "ONLINE", "PRIMARY"), m("b", "ONLINE", "SECONDARY"), m("c", "ONLINE", "SECONDARY")]

  test "three ONLINE members with a primary: nothing to say" do
    assert Rule.findings_for(%{"server1" => {:ok, healthy()}}, 3) == []
  end

  test "fleets without a group (every view empty) are not this rule's business" do
    assert Rule.findings_for(%{"server1" => {:ok, []}, "server2" => {:ok, []}}, 3) == []
    assert Rule.findings_for(%{}, 3) == []
  end

  test "no ONLINE primary in any view is critical" do
    view = [
      m("a", "UNREACHABLE", "PRIMARY"),
      m("b", "ONLINE", "SECONDARY"),
      m("c", "ONLINE", "SECONDARY")
    ]

    assert [%{severity: :critical, scope_key: "mysql-group-primary"} | _] =
             Rule.findings_for(%{"server2" => {:ok, view}}, 3)
  end

  test "a member missing from the group is a warning that names the count" do
    view = [m("a", "ONLINE", "PRIMARY"), m("b", "ONLINE", "SECONDARY")]

    assert [%{severity: :warning, scope_key: "mysql-group-members", message: msg}] =
             Rule.findings_for(%{"server1" => {:ok, view}}, 3)

    assert msg =~ "2 of 3"
  end

  test "a member that is RECOVERING or UNREACHABLE counts as not ONLINE and is named" do
    view = [
      m("a", "ONLINE", "PRIMARY"),
      m("b", "RECOVERING", "SECONDARY"),
      m("c", "ONLINE", "SECONDARY")
    ]

    assert [%{severity: :warning, message: msg}] =
             Rule.findings_for(%{"server1" => {:ok, view}}, 3)

    assert msg =~ "b RECOVERING"
  end

  test "the view that has a primary wins over a minority member's view" do
    minority = [m("a", "ERROR", "")]

    assert Rule.findings_for(%{"server1" => {:ok, minority}, "server2" => {:ok, healthy()}}, 3) ==
             []
  end

  test "every host unreadable is a warning, not silence" do
    assert [%{severity: :warning, scope_key: "mysql-group-unreadable"}] =
             Rule.findings_for(
               %{"server1" => {:error, :timeout}, "server2" => {:error, :timeout}},
               3
             )
  end
end

defmodule OpsCenter.Maintenance.IncidentLinkTest do
  @moduledoc "B-2556: what an incident restart's approver sees about the linked situation."
  use ExUnit.Case, async: true

  alias OpsCenter.Maintenance.IncidentLink

  defp situation(roots),
    do: {:situation, %{id: "s", title: "t", status: :open, band: "P2", projects: ["p"], root_entities: roots}}

  test "a situation's scope is read from its ROOT entities" do
    assert %{"scope" => "host"} =
             IncidentLink.describe(situation(["server:server5", "error:nxdomain"]))

    assert %{"scope" => "project"} =
             IncidentLink.describe(situation(["project:app_c", "error:nxdomain"]))

    assert %{"scope" => "fleet"} = IncidentLink.describe(situation(["fleet"]))
    assert %{"scope" => "unknown"} = IncidentLink.describe(situation([]))
  end

  test "B-5119: an nxdomain incident names the guest resolver first" do
    assert IncidentLink.symptom_units()["nxdomain"] == ["unbound", "systemd-resolved"]
  end

  test "only an incident restart has a context" do
    assert IncidentLink.context("restart_host_unit", %{"server" => "s", "unit" => "u"}) == nil
    assert IncidentLink.context("recycle_vm", %{"reason" => "incident"}) == nil
    assert IncidentLink.context("restart_host_unit", nil) == nil

    assert %{"link" => "unresolved"} =
             IncidentLink.context("restart_host_unit", %{
               "reason" => "incident",
               "server" => "s",
               "unit" => "u"
             })
  end
end

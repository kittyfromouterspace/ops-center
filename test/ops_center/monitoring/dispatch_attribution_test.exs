defmodule OpsCenter.Monitoring.DispatchAttributionTest do
  @moduledoc """
  End to end: a dispatched finding lands on the board with its owner project,
  its category, and the right affected-project rows — and those rows follow
  the finding as it changes.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DepVulnerable
  alias OpsCenter.Monitoring.Rules.DiskHigh

  require Ash.Query

  defp alert_for(service_name) do
    Alert
    |> Ash.Query.filter(service_name == ^service_name)
    |> Ash.read_one!(authorize?: false)
  end

  defp links(alert) do
    AlertAffectedProject
    |> Ash.Query.filter(alert_id == ^alert.id)
    |> Ash.read!(authorize?: false)
    |> Map.new(&{&1.project_id, &1.via})
  end

  defp replica!(project, server) do
    ReplicaState
    |> Ash.Changeset.for_create(:create, %{project_id: project.id, server_id: server.id}, authorize?: false)
    |> Ash.create!()
  end

  test "a project finding gets its owner, category and an :owner link" do
    project = Factory.create!(:project)
    scope = "#{project.slug}/quill@2.0.3"

    :ok =
      Monitoring.dispatch_findings([
        %Finding{
          rule_module: DepVulnerable,
          scope_key: scope,
          severity: :warning,
          message: "advisory"
        }
      ])

    alert = alert_for(scope)
    assert alert.project_id == project.id
    assert alert.category == :dependencies
    assert links(alert) == %{project.id => :owner}
  end

  test "an unowned host finding is linked to every project on that host" do
    server = Factory.create!(:server)
    a = Factory.create!(:project)
    b = Factory.create!(:project)
    _elsewhere = Factory.create!(:project)
    replica!(a, server)
    replica!(b, server)

    :ok =
      Monitoring.dispatch_findings([
        %Finding{
          rule_module: DiskHigh,
          scope_key: server.name,
          severity: :warning,
          message: "disk",
          server: server.name
        }
      ])

    alert = alert_for(server.name)
    assert alert.project_id == nil
    assert alert.category == :capacity
    assert links(alert) == %{a.id => :host, b.id => :host}
  end

  test "links are re-synced when the finding's audience changes" do
    server = Factory.create!(:server)
    a = Factory.create!(:project)
    b = Factory.create!(:project)
    replica!(a, server)

    finding = %Finding{
      rule_module: DiskHigh,
      scope_key: server.name,
      severity: :warning,
      message: "disk",
      server: server.name
    }

    :ok = Monitoring.dispatch_findings([finding])
    assert links(alert_for(server.name)) == %{a.id => :host}

    # Now the finding names an owner: the host fan-out is replaced by it.
    :ok = Monitoring.dispatch_findings([%{finding | project: b.slug}])
    alert = alert_for(server.name)
    assert alert.project_id == b.id
    assert links(alert) == %{b.id => :owner}
  end
end

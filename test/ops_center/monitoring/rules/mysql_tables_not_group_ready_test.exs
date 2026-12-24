defmodule OpsCenter.Monitoring.Rules.MysqlTablesNotGroupReadyTest do
  # B-45: a migration that adds a table without a primary key (or not on
  # InnoDB) breaks writes under Group Replication. The rule names them.
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MysqlTablesNotGroupReady, as: Rule

  test "no group: not this rule's business, whatever the tables" do
    assert Rule.findings_for(false, {:ok, ["app.t:no_primary_key"]}) == []
  end

  test "a group with only fit tables: nothing to say" do
    assert Rule.findings_for(true, {:ok, []}) == []
  end

  test "unfit tables in a group: one warning naming each" do
    [finding] =
      Rule.findings_for(true, {:ok, ["app.pivot:no_primary_key", "app.log:engine_MyISAM"]})

    assert finding.rule_module == Rule
    assert finding.severity == :warning
    assert finding.scope_key == "mysql-unfit-tables"
    assert finding.message =~ "app.pivot (no primary key)"
    assert finding.message =~ "app.log (engine MyISAM)"
    assert finding.metadata["tables"] == ["app.pivot:no_primary_key", "app.log:engine_MyISAM"]
  end

  test "the primary does not answer: silent (MysqlGroupDegraded reports the group)" do
    assert Rule.findings_for(true, {:error, :econnrefused}) == []
  end

  test "its runbook exists" do
    assert File.exists?(Path.join("infrastructure/runbooks", Rule.runbook_path()))
  end
end

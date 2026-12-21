defmodule OpsCenter.Monitoring.Rules.LogsUnreadableTest do
  @moduledoc """
  B-5113: logs are collected but ops center cannot read them, because it has
  no (or a wrong) VictoriaLogs select password. Nothing alerted on a new install.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.LogsUnreadable

  @select_disabled "requests to /select/* are disabled with -select.disable command-line flag"

  test "classifies the two password causes and nothing else" do
    assert LogsUnreadable.classify({:error, {:http, 400, @select_disabled}}) == :no_password
    assert LogsUnreadable.classify({:error, {:http, 401, "Unauthorized"}}) == :wrong_password
    assert LogsUnreadable.classify({:error, {:http, 403, ""}}) == :wrong_password

    # Readable, a bad query, or a store that is down are not this rule's signal.
    assert LogsUnreadable.classify({:ok, []}) == nil
    assert LogsUnreadable.classify({:error, {:http, 400, "cannot parse query"}}) == nil
    assert LogsUnreadable.classify({:error, %Req.TransportError{reason: :econnrefused}}) == nil
    assert LogsUnreadable.classify({:error, :unknown_server}) == nil
  end

  test "one finding per unreadable host, naming the cause and the fix" do
    findings =
      LogsUnreadable.findings([
        {"server1", {:error, {:http, 400, @select_disabled}}},
        {"server2", {:error, {:http, 401, "Unauthorized"}}},
        {"server3", {:ok, []}}
      ])

    assert [%{scope_key: "server1"} = s1, %{scope_key: "server2"} = s2] =
             Enum.sort_by(findings, & &1.scope_key)

    assert s1.message =~ "no VictoriaLogs select password"
    assert s2.message =~ "rejected"
    assert s1.metadata["recommended_action"] =~ "victorialogs"
    assert s1.rule_module == LogsUnreadable
  end

  test "is registered, with a category and a runbook" do
    assert LogsUnreadable in Registry.rules()
    assert LogsUnreadable.runbook_path() == "logs-unreadable.md"
    assert File.exists?(Path.join("infrastructure/runbooks", LogsUnreadable.runbook_path()))
  end
end

defmodule OpsCenter.Monitoring.Rules.MeiliShipFailingTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeiliShipFailing, as: Rule

  defp ok(server), do: %{server: server, ok?: true, error: nil}
  defp fail(server, error), do: %{server: server, ok?: false, error: error}

  describe "findings_for/1 (pure decision core)" do
    test "quiet when every host's last send succeeded" do
      assert Rule.findings_for([ok("server4"), ok("server5")]) == []
    end

    test "one warning finding per failed host, scoped to the server" do
      assert [%{severity: :warning, scope_key: "server4"} = f] =
               Rule.findings_for([
                 fail("server4", {:error, {:missing_snapshot, "hot/meili@x"}}),
                 ok("server5")
               ])

      assert f.message =~ "send to server4 failed"
      assert f.message =~ "missing_snapshot"
      assert f.metadata["server"] == "server4"
    end

    test "every host failing yields a finding each (a builder-wide send outage)" do
      assert [%{scope_key: "server4"}, %{scope_key: "server5"}] =
               Rule.findings_for([
                 fail("server4", {:error, :enospc}),
                 fail("server5", {:error, :enospc})
               ])
    end

    test "empty input is quiet" do
      assert Rule.findings_for([]) == []
    end
  end
end

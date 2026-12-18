defmodule OpsCenter.Jobs.MeiliReplicationTickTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Jobs.MeiliReplicationTick

  setup do
    prev = Application.get_env(:ops_center, :meili_replication)
    on_exit(fn -> Application.put_env(:ops_center, :meili_replication, prev || []) end)
    :ok
  end

  test "ships dark: all three cadences self-gate → perform returns :ok with no RPCs" do
    # No :meili_replication config → enabled/transport_enabled/activation_enabled
    # all default false, and no replicas/targets, so every cadence is a no-op and
    # nothing reaches the fusebox RPC path.
    Application.put_env(:ops_center, :meili_replication, [])

    assert MeiliReplicationTick.perform(%Oban.Job{args: %{}}) == :ok
  end
end

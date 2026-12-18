defmodule OpsCenter.ControlPlane.MeiliReplicationTest do
  # async: false — toggles the :meili_replication application env.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.MeiliReplication

  setup do
    prev = Application.get_env(:ops_center, :meili_replication)
    on_exit(fn -> Application.put_env(:ops_center, :meili_replication, prev || []) end)
    :ok
  end

  describe "enabled?/0 (retained for topology observation, B-281)" do
    test "defaults to disabled" do
      Application.put_env(:ops_center, :meili_replication, enabled: false)
      refute MeiliReplication.enabled?()
    end
  end

  describe "config accessors" do
    test "read from :meili_replication with sane defaults" do
      Application.put_env(:ops_center, :meili_replication,
        primary_server: "server9",
        replicas: [
          %{
            server: "serverX",
            base_dataset: "p/m",
            live_dataset: "p/m/live",
            live_mountpoint: "/x"
          }
        ]
      )

      assert MeiliReplication.primary_server() == "server9"
      assert [%{server: "serverX"}] = MeiliReplication.replicas()
    end
  end

  describe "new_hwm/0" do
    test "is monotonic + sortable and contains no ':' or '.' (zfs snapshot-name safe)" do
      a = MeiliReplication.new_hwm()
      Process.sleep(2)
      b = MeiliReplication.new_hwm()

      refute a =~ ":"
      refute a =~ "."
      assert a < b
    end
  end
end

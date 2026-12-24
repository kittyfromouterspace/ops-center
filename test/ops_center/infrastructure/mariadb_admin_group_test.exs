defmodule OpsCenter.Infrastructure.MariaDBAdminGroupTest do
  @moduledoc """
  B-31: MySQL Group Replication. A group member lists Group Replication's own
  channels in SHOW REPLICA STATUS; they are not async replication. The
  primary reads as "replicates from nobody" (so it stays the writable host),
  a secondary reads as a replica with the member's state.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.MariaDBAdmin

  defp channel(name, io \\ "Yes", sql \\ "Yes") do
    %{
      "Channel_Name" => name,
      "Replica_IO_Running" => io,
      "Replica_SQL_Running" => sql,
      "Auto_Position" => 1,
      "Retrieved_Gtid_Set" => "",
      "Last_IO_Error" => "",
      "Last_SQL_Error" => "",
      "Seconds_Behind_Source" => 0
    }
  end

  describe "mysql_replication/2" do
    test "an async replica keeps reporting its default channel" do
      assert {:ok, %{io_running: "Yes", sql_running: "Yes", seconds_behind: 0}} =
               MariaDBAdmin.mysql_replication([channel("")], nil)
    end

    test "a host with no replication at all replicates from nobody" do
      assert {:ok, nil} = MariaDBAdmin.mysql_replication([], nil)
    end

    test "the group primary replicates from nobody, whatever its GR channels say" do
      rows = [
        channel("group_replication_applier", "No"),
        channel("group_replication_recovery", "No", "No")
      ]

      self = %{state: "ONLINE", role: "PRIMARY", queue: 0}

      assert {:ok, nil} = MariaDBAdmin.mysql_replication(rows, self)
    end

    test "an ONLINE secondary is a healthy replica" do
      rows = [channel("group_replication_applier", "No")]
      self = %{state: "ONLINE", role: "SECONDARY", queue: 0}

      assert {:ok, %{io_running: "Yes", sql_running: "Yes", seconds_behind: 0, group: true}} =
               MariaDBAdmin.mysql_replication(rows, self)
    end

    test "a secondary with a backlog has an unknown lag, not zero" do
      self = %{state: "ONLINE", role: "SECONDARY", queue: 40}

      assert {:ok, %{io_running: "Yes", seconds_behind: nil}} =
               MariaDBAdmin.mysql_replication([], self)
    end

    test "a member that is not ONLINE is a broken replica and says why" do
      self = %{state: "RECOVERING", role: "SECONDARY", queue: 0}

      assert {:ok,
              %{
                io_running: "No",
                sql_running: "No",
                last_io_error: "group member state RECOVERING"
              }} =
               MariaDBAdmin.mysql_replication([], self)
    end

    test "a member in ERROR (left the majority) is broken even without a role" do
      self = %{state: "ERROR", role: "", queue: nil}

      assert {:ok, %{io_running: "No", last_io_error: "group member state ERROR"}} =
               MariaDBAdmin.mysql_replication([], self)
    end
  end

  describe "parse_group_members/1" do
    test "maps performance_schema rows to members" do
      rows = [
        %{
          "MEMBER_ID" => "u1",
          "MEMBER_HOST" => "10.0.0.1",
          "MEMBER_PORT" => 3307,
          "MEMBER_STATE" => "ONLINE",
          "MEMBER_ROLE" => "PRIMARY"
        },
        %{
          "MEMBER_ID" => "u2",
          "MEMBER_HOST" => "10.0.0.2",
          "MEMBER_PORT" => 3307,
          "MEMBER_STATE" => "UNREACHABLE",
          "MEMBER_ROLE" => "SECONDARY"
        }
      ]

      assert [
               %{uuid: "u1", host: "10.0.0.1", port: 3307, state: "ONLINE", role: "PRIMARY"},
               %{uuid: "u2", host: "10.0.0.2", state: "UNREACHABLE", role: "SECONDARY"}
             ] = MariaDBAdmin.parse_group_members(rows)
    end

    test "a host that is in no group has no members" do
      assert MariaDBAdmin.parse_group_members([]) == []
    end
  end

  # B-45: the async tools (promote/configure/seed) must never touch a member
  # of a group: promoting a secondary lifts super_read_only and forks its
  # GTID history.
  describe "group_guard/1" do
    test "a host in no group may be used by the async tools" do
      assert MariaDBAdmin.group_guard([]) == :ok
    end

    test "a member in any state is refused, naming the state" do
      for state <- ~w(ONLINE RECOVERING ERROR UNREACHABLE OFFLINE) do
        assert MariaDBAdmin.group_guard([%{"MEMBER_STATE" => state}]) ==
                 {:error, {:group_replication_member, state}}
      end
    end
  end
end

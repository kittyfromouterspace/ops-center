defmodule OpsCenter.Infrastructure.DbcheckTest do
  @moduledoc """
  B-47: opscenter-dbcheck takes the reboot wave's actions (promote the MySQL
  member, Sentinel failover) only on its loopback listener, for the host agent;
  the mesh listener HAProxy reads stays read-only. The checks live in
  fixtures/dbcheck_test.py and run the real script with fake MySQL/Redis.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../infrastructure/roles/dbcheck/files/opscenter-dbcheck", __DIR__)
  @checks Path.expand("fixtures/dbcheck_test.py", __DIR__)

  test "routing, promote, Sentinel reads and failover" do
    {out, code} = System.cmd("python3", ["-I", "-B", @checks, @script], stderr_to_stdout: true)
    assert code == 0, out
    assert out =~ "ok"
  end
end

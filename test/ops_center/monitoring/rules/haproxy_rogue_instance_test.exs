defmodule OpsCenter.Monitoring.Rules.HaproxyRogueInstanceTest do
  @moduledoc """
  B-601: `count_tenant_masters/1` counts only the TENANT-edge haproxy masters
  (cmdline loads /etc/haproxy/haproxy.cfg, PPID not itself a haproxy PID), so a
  sidecar haproxy (pg-replica-proxy on its own config/ports) no longer inflates
  the count into a permanent false 'rogue' — while a genuine second tenant
  master is still caught.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.HaproxyRogueInstance, as: Rule

  # Real fleet shape (server4, 2026-07-14): tenant haproxy.service = 1 master
  # (PPID 1) + workers; pg-replica-proxy.service = its own master + worker on
  # /etc/haproxy/pg-replica-proxy.cfg. Only the tenant master must count.
  test "healthy fleet with pg-replica-proxy running → exactly 1 (no false rogue)" do
    ps = """
        2033910       1 /usr/sbin/haproxy -sf 2033912 -x sockpair@4 -Ws -f /etc/haproxy/haproxy.cfg -p /run/haproxy.pid -S /run/haproxy-master.sock
        2033912 2033910 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -p /run/haproxy.pid -S /run/haproxy-master.sock
        2227811 2033910 /usr/sbin/haproxy -sf 2033912 -x sockpair@4 -Ws -f /etc/haproxy/haproxy.cfg -p /run/haproxy.pid -S /run/haproxy-master.sock
        2201635       1 /usr/sbin/haproxy -Ws -f /etc/haproxy/pg-replica-proxy.cfg -p /run/pg-replica-proxy.pid -S /run/pg-replica-master.sock
        2201638 2201635 /usr/sbin/haproxy -Ws -f /etc/haproxy/pg-replica-proxy.cfg -p /run/pg-replica-proxy.pid -S /run/pg-replica-master.sock
    """

    assert Rule.count_tenant_masters(ps) == 1
  end

  test "a genuine second tenant master (manual `haproxy -sf … -f haproxy.cfg` rogue) is caught" do
    ps = """
        2033910       1 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -p /run/haproxy.pid -S /run/haproxy-master.sock
        2033912 2033910 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -p /run/haproxy.pid -S /run/haproxy-master.sock
        2500000       1 /usr/sbin/haproxy -sf 2033910 -f /etc/haproxy/haproxy.cfg -p /run/haproxy.pid -S /run/haproxy-master.sock
    """

    assert Rule.count_tenant_masters(ps) == 2
  end

  test "draining old-generation workers (children of the master) never inflate the count" do
    ps = """
        2033910       1 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -S /run/haproxy-master.sock
        2033912 2033910 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -S /run/haproxy-master.sock
        2033913 2033910 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -S /run/haproxy-master.sock
        2227811 2033910 /usr/sbin/haproxy -Ws -f /etc/haproxy/haproxy.cfg -S /run/haproxy-master.sock
    """

    assert Rule.count_tenant_masters(ps) == 1
  end

  test "only sidecar haproxy present (no tenant edge) → 0" do
    ps = """
        2201635       1 /usr/sbin/haproxy -Ws -f /etc/haproxy/pg-replica-proxy.cfg -p /run/pg-replica-proxy.pid
        2201638 2201635 /usr/sbin/haproxy -Ws -f /etc/haproxy/pg-replica-proxy.cfg -p /run/pg-replica-proxy.pid
    """

    assert Rule.count_tenant_masters(ps) == 0
  end

  test "no haproxy processes → 0" do
    assert Rule.count_tenant_masters("") == 0
  end

  test "route is notify, not a page" do
    assert Rule.route() == :notify
  end
end

defmodule OpsCenter.HAProxyStatusTest do
  use ExUnit.Case, async: true

  alias OpsCenter.HAProxyStatus

  # Real `show stat` output captured from server4 (2026-07-14). Trimmed to the
  # header + a few representative rows; the header carries the full column set
  # so name-based indexing is exercised exactly as in production.
  @header "# pxname,svname,qcur,qmax,scur,smax,slim,stot,bin,bout,dreq,dresp,ereq,econ,eresp,wretr,wredis,status,weight,act,bck,chkfail,chkdown,lastchg,downtime,qlimit,pid,iid,sid,throttle,lbtot,tracked,type,rate,rate_lim,rate_max,check_status,check_code,check_duration,hrsp_1xx,hrsp_2xx"

  @rows [
    # be_build_agent/s4 — DOWN, Layer4 connection refused
    "be_build_agent,s4,0,0,0,0,,0,0,0,,0,,0,0,0,0,DOWN,1,1,0,0,1,1604362,1604362,,1,7,1,,0,,2,0,,0,L4CON,,0,0,0",
    # be_example_app/s4 — UP, Layer7 check passed, 53ms
    "be_example_app,s4,0,0,0,5,,4331,8279850,182110144,,0,,16,6,75,23,UP,1,1,0,375,184,1417,13424,,1,10,1,,155,,2,0,,9,L7OK,200,53,79,4052",
    # be_xmpp_c2s/xmpp-local — UP, Layer4 check passed (the previously-invisible XMPP service)
    "be_xmpp_c2s,xmpp-local,0,0,2,5,,369,655412,2225938,,0,,0,0,0,0,UP,1,1,0,0,0,412538,0,,1,16,1,,78,,2,0,,2,L4OK,,0,,,",
    # be_example_app/BACKEND — aggregate row, empty check_status
    "be_example_app,BACKEND,0,0,0,6,5000,8963,16538513,317985904,0,0,,189,27,141,47,UP,2,2,0,,50,1422,1561,,1,10,0,,317,,1,0,,14,,,,154,7949"
  ]

  defp parse, do: HAProxyStatus.parse(Enum.join([@header | @rows], "\n"), "server4")

  test "parses status by column name and tags the server" do
    rows = parse()
    assert length(rows) == 4
    assert Enum.all?(rows, &(&1["server"] == "server4"))
  end

  test "extracts DOWN backend with its Layer4 check detail" do
    row = Enum.find(parse(), &(&1["backend"] == "be_build_agent" and &1["svname"] == "s4"))
    assert row["status"] == "DOWN"
    assert row["check_status"] == "L4CON"
    assert row["last_change_s"] == 1_604_362
  end

  test "extracts UP backend with check latency" do
    row = Enum.find(parse(), &(&1["backend"] == "be_example_app" and &1["svname"] == "s4"))
    assert row["status"] == "UP"
    assert row["check_status"] == "L7OK"
    assert row["check_ms"] == 53
  end

  test "surfaces the XMPP c2s backend (previously invisible to MCP)" do
    row = Enum.find(parse(), &(&1["backend"] == "be_xmpp_c2s"))
    assert row["status"] == "UP"
    assert row["svname"] == "xmpp-local"
  end

  test "empty check_status (aggregate BACKEND row) becomes nil, not empty string" do
    row = Enum.find(parse(), &(&1["backend"] == "be_example_app" and &1["svname"] == "BACKEND"))
    assert row["status"] == "UP"
    assert row["check_status"] == nil
  end
end

defmodule OpsCenter.Infrastructure.PatroniQuorumParityTest do
  @moduledoc """
  B-2525: the majority-leader rule exists twice and the two must agree.

    1. `OpsCenter.Infrastructure.Patroni.quorum/1` — what ops_center (the
       PatroniMember converger, the pool rule, cluster_status) believes.
    2. `infrastructure/roles/pgbouncer/files/patroni-quorum-leader` — what each
       host's pgbouncer-leader-update routes writes to.

  If they diverge, the control plane and the data path disagree about who the
  leader is during exactly the partition both exist for. Same fencing logic as
  `CertbotFlagParityTest`: run the real artefact, fail the build on drift.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.Patroni

  # These run the REAL host scripts with python3. The harness's coding_agent VM
  # (Alpine) has no python3 (B-2525 follow-up: add it to that image), and an
  # :enoent there failed every ops_center harness gate from #306 on. Skip
  # there with the reason in the report; the local gate, where python3
  # exists, still runs them.
  if is_nil(System.find_executable("python3")) do
    @moduletag skip: "python3 not installed; these tests execute the host-side python scripts"
  end

  @script Path.expand(
            "../../../infrastructure/roles/pgbouncer/files/patroni-quorum-leader",
            __DIR__
          )

  # The production fleet: server3, server4, server5.
  @voters 3

  defp member(name, role, host), do: %{"name" => name, "role" => role, "state" => "streaming", "host" => host}

  defp view(ip, members), do: {ip, %{"members" => members, "scope" => "ops_infra"}}

  defp s3, do: member("server3", "replica", "10.80.3.1")
  defp s4(role), do: member("server4", role, "10.80.4.1")
  defp s5(role), do: member("server5", role, "10.80.5.1")

  # Each case: the views one node could reach, and the expected leader host
  # (nil = no majority verdict).
  defp cases do
    nov5_truth = [s3(), s4("leader")]
    nov5_wedged = [s3(), s4("replica"), s5("leader")]
    nov7_truth = [s3(), s4("leader")]
    nov7_wedged = [s3(), s4("leader"), s5("replica")]
    healthy = [s3(), s4("leader"), s5("replica")]

    [
      {"nov5 all views",
       [
         view("10.80.5.1", nov5_wedged),
         view("10.80.3.1", nov5_truth),
         view("10.80.4.1", nov5_truth)
       ], "10.80.4.1"},
      {"nov5 from server5 (own view hidden)", [view("10.80.3.1", nov5_truth), view("10.80.4.1", nov5_truth)],
       "10.80.4.1"},
      {
        "nov5 from server4 (own view hidden)",
        # ── --member-ok: pg-replica-proxy's health check ─────────────────────
        [view("10.80.3.1", nov5_truth), view("10.80.5.1", nov5_wedged)],
        nil
      },
      {"nov5 on the wedged node, only its own view", [view("10.80.5.1", nov5_wedged)], nil},
      {"nov7 from server4", [view("10.80.3.1", nov7_truth), view("10.80.5.1", nov7_wedged)], "10.80.4.1"},
      {"healthy, two views", [view("10.80.3.1", healthy), view("10.80.5.1", healthy)], "10.80.4.1"},
      {"nothing reachable", [], nil}
    ]
  end

  defp rmember(name, role, host, opts) do
    %{
      "name" => name,
      "role" => role,
      "state" => Keyword.get(opts, :state, if(role == "leader", do: "running", else: "streaming")),
      "host" => host,
      "lag" => Keyword.get(opts, :lag, 0),
      "tags" => Keyword.get(opts, :tags, %{})
    }
  end

  defp member_ok(dir, host, views, max_lag \\ "16MB", extra \\ []) do
    path = Path.join(dir, "member-#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(Enum.map(views, fn {ip, body} -> [ip, body] end)))

    {_out, code} =
      System.cmd(
        "python3",
        [
          "-I",
          @script,
          "--member-ok",
          host,
          "--max-lag",
          max_lag
        ] ++
          extra ++
          [
            "--voters",
            "#{@voters}",
            "--views-json",
            path
          ],
        stderr_to_stdout: true
      )

    code
  end

  # B-5210: the follower tier's check — a confirmed streaming replica only.
  defp replica_ok(dir, host, views), do: member_ok(dir, host, views, "16MB", ["--replica-only"])

  @tag :tmp_dir
  test "--member-ok: the wedged member is DOWN even though it calls itself fresh", %{tmp_dir: dir} do
    s3 = rmember("server3", "replica", "10.80.3.1", tags: %{"noloadbalance" => true})
    leader = rmember("server4", "leader", "10.80.4.1", [])
    # Nov 7 shape: server5's stale view lists itself streaming at lag 0.
    wedged_self = rmember("server5", "replica", "10.80.5.1", [])

    truth = [s3, leader]
    stale = [s3, leader, wedged_self]

    views = [view("10.80.3.1", truth), view("10.80.4.1", truth), view("10.80.5.1", stale)]

    assert member_ok(dir, "10.80.5.1", views) == 1, "wedged server5 must not serve reads"
    assert member_ok(dir, "10.80.4.1", views) == 0, "the confirmed leader serves reads"
    assert member_ok(dir, "10.80.3.1", views) == 1, "noloadbalance stays excluded"
  end

  @tag :tmp_dir
  test "--member-ok: a healthy replica serves until it lags past the bound", %{tmp_dir: dir} do
    leader = rmember("server4", "leader", "10.80.4.1", [])
    s3 = rmember("server3", "replica", "10.80.3.1", tags: %{"noloadbalance" => true})
    fresh = rmember("server5", "replica", "10.80.5.1", lag: 1024)
    behind = rmember("server5", "replica", "10.80.5.1", lag: 64 * 1024 * 1024)

    healthy = [view("10.80.3.1", [s3, leader, fresh]), view("10.80.4.1", [s3, leader, fresh])]
    lagging = [view("10.80.3.1", [s3, leader, behind]), view("10.80.4.1", [s3, leader, behind])]

    assert member_ok(dir, "10.80.5.1", healthy) == 0
    assert member_ok(dir, "10.80.5.1", lagging) == 1
  end

  @tag :tmp_dir
  test "--member-ok: with no majority it falls back to the member's own answer", %{tmp_dir: dir} do
    # One view of 3 voters => no verdict => the script asks 127.0.0.1:8008 itself.
    # Nothing listens there in the test env, so the fallback answers DOWN —
    # proving it did not invent an UP from a single view.
    lone = [view("127.0.0.1", [rmember("server5", "leader", "127.0.0.1", [])])]

    assert member_ok(dir, "127.0.0.1", lone) == 1
  end

  @tag :tmp_dir
  test "--member-ok --replica-only: the leader is refused, a healthy replica admitted", %{
    tmp_dir: dir
  } do
    leader = rmember("server4", "leader", "10.80.4.1", [])
    s3 = rmember("server3", "replica", "10.80.3.1", tags: %{"noloadbalance" => true})
    fresh = rmember("server5", "replica", "10.80.5.1", lag: 1024)
    behind = rmember("server5", "replica", "10.80.5.1", lag: 64 * 1024 * 1024)

    healthy = [view("10.80.3.1", [s3, leader, fresh]), view("10.80.4.1", [s3, leader, fresh])]
    lagging = [view("10.80.3.1", [s3, leader, behind]), view("10.80.4.1", [s3, leader, behind])]

    assert replica_ok(dir, "10.80.4.1", healthy) == 1, "the confirmed leader is not a follower"
    assert replica_ok(dir, "10.80.5.1", healthy) == 0, "a fresh streaming replica is"
    assert replica_ok(dir, "10.80.5.1", lagging) == 1, "a lagging replica is not"
    assert replica_ok(dir, "10.80.3.1", healthy) == 1, "noloadbalance stays excluded"
    # The plain check is unchanged: the leader still serves the fallback tier.
    assert member_ok(dir, "10.80.4.1", healthy) == 0
  end

  @tag :tmp_dir
  test "--member-ok --replica-only: the wedged member stays refused", %{tmp_dir: dir} do
    s3 = rmember("server3", "replica", "10.80.3.1", tags: %{"noloadbalance" => true})
    leader = rmember("server4", "leader", "10.80.4.1", [])
    wedged_self = rmember("server5", "replica", "10.80.5.1", [])

    truth = [s3, leader]
    stale = [s3, leader, wedged_self]
    views = [view("10.80.3.1", truth), view("10.80.4.1", truth), view("10.80.5.1", stale)]

    assert replica_ok(dir, "10.80.5.1", views) == 1
  end

  @tag :tmp_dir
  test "--member-ok --replica-only: with no majority it asks the member's /replica", %{
    tmp_dir: dir
  } do
    # Nothing listens on 127.0.0.1:8008 in the test env: DOWN, not an invented UP.
    lone = [view("127.0.0.1", [rmember("server5", "replica", "127.0.0.1", [])])]
    assert replica_ok(dir, "127.0.0.1", lone) == 1
  end

  test "--replica-only falls back to Patroni's replica-only endpoint" do
    src = File.read!(@script)
    assert src =~ ~s|/replica?lag=|
    assert src =~ ~s|/read-only?lag=|
  end

  @tag :tmp_dir
  test "the host script and Patroni.quorum/1 reach the same verdict on every case", %{
    tmp_dir: dir
  } do
    for {name, views, expected} <- cases() do
      elixir_host =
        case Patroni.quorum(views, @voters) do
          {:ok, %{leader: leader}} ->
            views
            |> Enum.flat_map(fn {_ip, body} -> body["members"] end)
            |> Enum.find_value(&(&1["name"] == leader and &1["host"]))

          :no_quorum ->
            nil
        end

      path = Path.join(dir, "views.json")
      File.write!(path, Jason.encode!(Enum.map(views, fn {ip, body} -> [ip, body] end)))

      {out, code} =
        System.cmd("python3", ["-I", @script, "--voters", "#{@voters}", "--views-json", path], stderr_to_stdout: false)

      script_host = if code == 0, do: String.trim(out)

      assert elixir_host == expected, "#{name}: Patroni.quorum/1 said #{inspect(elixir_host)}"

      assert script_host == expected,
             "#{name}: patroni-quorum-leader said #{inspect(script_host)} (exit #{code})"

      assert code in [0, 2], "#{name}: unexpected exit #{code}"
    end
  end
end

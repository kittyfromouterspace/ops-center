defmodule OpsCenter.Infrastructure.PatroniRaftWatchdogTest do
  @moduledoc """
  B-2525: the host-local raft-wedge backstop
  (`infrastructure/roles/patroni_raft_watchdog/files/patroni-raft-watchdog`).

  Two fences, run against the real scripts:

    * the decision table: it restarts patroni ONLY when the member is both
      absent from the majority view AND its raft journal is stale, never
      without a majority verdict, never inside the backoff, never when patroni
      is down;
    * `patroni-quorum-leader --listed` agrees with `Patroni.quorum/2` about
      which members the majority lists, so the watchdog and the converger can
      never disagree about whether a member is absent.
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

  @infra Path.expand("../../../infrastructure", __DIR__)
  @watchdog Path.join(@infra, "roles/patroni_raft_watchdog/files/patroni-raft-watchdog")
  @helper Path.join(@infra, "roles/pgbouncer/files/patroni-quorum-leader")
  @voters 3

  defp decide(journal_age, listed_status, since_restart, active, absent_for \\ nil, raft_replied \\ true) do
    args =
      ["-I", @watchdog, "--dry-run"] ++
        ["--journal-age", to_string(journal_age || "none")] ++
        ["--listed-status", to_string(listed_status)] ++
        ["--since-restart", to_string(since_restart || "none")] ++
        ["--active", if(active, do: "yes", else: "no")] ++
        ["--absent-for", to_string(absent_for || "none")] ++
        ["--raft-replied", if(raft_replied, do: "yes", else: "no")]

    {out, 0} = System.cmd("python3", args)
    out |> String.split(":", parts: 2) |> hd()
  end

  describe "decision table" do
    test "the 2026-11-07 state (absent, journal frozen 3 h) restarts" do
      assert decide(3 * 3600, 1, nil, true) == "restart"
    end

    test "absent but the journal is still fresh: wait (the converger may be mid-heal)" do
      assert decide(120, 1, nil, true) == "none"
    end

    test "a stale journal alone never restarts a member the majority still lists" do
      assert decide(3600, 0, nil, true) == "none"
    end

    test "no majority verdict (this host partitioned) never restarts" do
      assert decide(3600, 2, nil, true) == "none"
    end

    test "inside the 30 min backoff it does not restart again" do
      assert decide(3600, 1, 600, true) == "none"
      assert decide(3600, 1, 1900, true) == "restart"
    end

    test "patroni not active is someone else's alert" do
      assert decide(3600, 1, nil, false) == "none"
    end

    test "no journal file means no evidence of a wedge" do
      assert decide(nil, 1, nil, true) == "none"
    end

    # 2026-11-08: server5 fell out of the majority three times in an hour while
    # its journal kept being written. PatroniMember healed it each time; the
    # watchdog must leave that window to the converger, then act if it can't.
    test "absent with a fresh journal waits for the converger, then acts at 20 min" do
      assert decide(120, 1, nil, true, 300) == "none"
      assert decide(120, 1, nil, true, 1300) == "restart"
    end

    test "raft not answering acts only after 3 min of absence" do
      assert decide(120, 1, nil, true, 60, false) == "none"
      assert decide(120, 1, nil, true, 200, false) == "restart"
    end

    test "the backoff holds every path" do
      assert decide(3600, 1, 600, true, 1300, false) == "none"
    end
  end

  describe "journal age" do
    # 2026-11-08 05:06:37: pysyncobj renamed `*.journal.meta.tmp` between the
    # glob and the stat, and the check died with FileNotFoundError. A dangling
    # symlink reproduces "listed, then gone" deterministically.
    @tag :tmp_dir
    test "a file that vanishes mid-check is skipped, never a crash", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "10.80.5.1:5010.journal"), "x")
      File.ln_s!(Path.join(dir, "gone"), Path.join(dir, "10.80.5.1:5010.journal.meta.tmp"))
      File.ln_s!(Path.join(dir, "gone2"), Path.join(dir, "10.80.5.1:5010.journal.meta"))

      {out, 0} = System.cmd("python3", ["-I", @watchdog, "--journal-age-of", dir])
      assert String.trim(out) =~ ~r/^\d+$/
    end

    @tag :tmp_dir
    test "only vanished files is 'no journal', not a crash", %{tmp_dir: dir} do
      File.ln_s!(Path.join(dir, "gone"), Path.join(dir, "10.80.5.1:5010.journal.meta.tmp"))

      assert {"none\n", 0} = System.cmd("python3", ["-I", @watchdog, "--journal-age-of", dir])
    end
  end

  describe "raft probe" do
    # With raft.password set, an unauthenticated `syncobj_admin -status` never
    # gets an answer, so the watchdog would read a healthy raft as dead and
    # restart patroni. It must authenticate, and in-process: a `-pass` argv
    # would expose the password to every local user through ps.
    defp probe(dir, raft) do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      marker = Path.join(dir, "syncobj_admin_called")
      fake = Path.join(bin, "syncobj_admin")
      File.write!(fake, "#!/bin/sh\necho \"$@\" > '#{marker}'\n")
      File.chmod!(fake, 0o755)

      yml = Path.join(dir, "patroni.yml")
      File.write!(yml, Jason.encode!(%{"name" => "server9", "raft" => raft}))

      {out, 0} =
        System.cmd("python3", ["-I", @watchdog, "--raft-status-of", yml],
          env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}]
        )

      {out, File.exists?(marker)}
    end

    @tag :tmp_dir
    test "a password-protected raft is never probed through a command line", %{tmp_dir: dir} do
      {out, called?} =
        probe(dir, %{"self_addr" => "127.0.0.1:1", "password" => "s3cret-raft-pass"})

      refute called?
      refute out =~ "s3cret-raft-pass"
      assert out =~ ~r/^(yes|no): /
    end

    @tag :tmp_dir
    test "without a password it still asks syncobj_admin", %{tmp_dir: dir} do
      {out, called?} = probe(dir, %{"self_addr" => "127.0.0.1:1"})

      assert called?
      assert out =~ ~r/^no: syncobj_admin: no status/
    end
  end

  describe "--listed parity with Patroni.quorum/2" do
    defp member(name, role, host), do: %{"name" => name, "role" => role, "state" => "streaming", "host" => host}

    defp view(ip, members), do: {ip, %{"members" => members, "scope" => "ops_infra"}}

    defp listed_code(dir, name, views) do
      path = Path.join(dir, "listed-#{System.unique_integer([:positive])}.json")
      File.write!(path, Jason.encode!(Enum.map(views, fn {ip, body} -> [ip, body] end)))

      {_out, code} =
        System.cmd(
          "python3",
          ["-I", @helper, "--listed", name, "--voters", "#{@voters}", "--views-json", path],
          stderr_to_stdout: true
        )

      code
    end

    defp elixir_code(name, views) do
      case Patroni.quorum(views, @voters) do
        {:ok, %{confirmed_members: confirmed}} -> if name in confirmed, do: 0, else: 1
        :no_quorum -> 2
      end
    end

    @tag :tmp_dir
    test "both say the same thing on the incident shapes", %{tmp_dir: dir} do
      s3 = member("server3", "replica", "10.80.3.1")
      s4 = member("server4", "leader", "10.80.4.1")
      s5 = member("server5", "replica", "10.80.5.1")

      truth = [s3, s4]
      wedged_self = [s3, s4, s5]
      healthy = [s3, s4, s5]

      cases = [
        {"nov7, server5 absent", "server5", [view("10.80.3.1", truth), view("10.80.5.1", wedged_self)], 1},
        {"nov7, server4 listed", "server4", [view("10.80.3.1", truth), view("10.80.5.1", wedged_self)], 0},
        {"healthy", "server5", [view("10.80.3.1", healthy), view("10.80.4.1", healthy)], 0},
        {"only its own view", "server5", [view("10.80.5.1", wedged_self)], 2},
        {"nothing reachable", "server5", [], 2}
      ]

      for {label, name, views, expected} <- cases do
        assert elixir_code(name, views) == expected, "#{label}: Patroni.quorum/2"

        assert listed_code(dir, name, views) == expected,
               "#{label}: patroni-quorum-leader --listed"
      end
    end
  end
end

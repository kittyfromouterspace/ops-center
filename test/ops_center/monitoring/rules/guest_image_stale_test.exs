defmodule OpsCenter.Monitoring.Rules.GuestImageStaleTest do
  @moduledoc """
  B-1071 — the layer no update signal described.

  The numbers are the fleet on 2026-09-06: `third_app` serving a
  userspace built 2026-07-27 on BOTH hosts, `blog` at 12 days, `build_agent` at
  7 — every one of them `health: ok` and converged.

  Two cases carry the most weight. `an image with no artifact row says nothing`
  is the B-147 rule (unknown must never render as fresh). And `the scope key is
  stable across deploys` is what makes the alert resolvable at all: keying on
  `vm_name` would mint a new scope every release, so a resolved row could never
  be matched to its successor.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.GuestImageStale

  @now ~U[2026-09-06 12:00:00Z]

  defp days_ago(n), do: DateTime.shift(@now, day: -n)

  defp project(slug, strategy \\ :vm_swap), do: %{id: "p-#{slug}", slug: slug, deploy_strategy: strategy}

  defp server(name), do: %{id: "s-#{name}", name: name}

  defp replica(slug, srv, hash, opts \\ []) do
    %{
      project_id: "p-#{slug}",
      server_id: "s-#{srv}",
      observed_version: hash,
      placement_name: Keyword.get(opts, :placement, "default"),
      vm_name:
        Keyword.get(
          opts,
          :vm_name,
          "#{slug}-#{if(is_binary(hash), do: String.slice(hash, 0, 12), else: "nil")}"
        ),
      last_heartbeat_at: Keyword.get(opts, :heartbeat, @now)
    }
  end

  defp artifact(hash, built_at), do: %{artifact_hash: hash, build_finished_at: built_at}

  defp run(replicas, projects, servers, artifacts),
    do: GuestImageStale.findings(replicas, projects, servers, artifacts, @now)

  describe "the real fleet cases" do
    test "third_app at 41 days is critical on BOTH hosts" do
      # The filesystem-based first version only ever saw server5's, because
      # server4's source image had been reaped. Keying on the artifact catches
      # both, which is the whole reason for the rewrite.
      f =
        run(
          [
            replica("third_app", "server4", "app_c"),
            replica("third_app", "server5", "app_c")
          ],
          [project("third_app")],
          [server("server4"), server("server5")],
          [artifact("app_c", days_ago(41))]
        )

      assert length(f) == 2
      assert Enum.all?(f, &(&1.severity == :critical))

      assert f |> Enum.map(& &1.scope_key) |> Enum.sort() ==
               ["server4/third_app", "server5/third_app"]

      assert hd(f).metadata["age_days"] == 41
    end

    test "build_agent at 7 days does not fire yet — but it IS evaluated" do
      # This replica was completely invisible to the filesystem version (its
      # source image was reaped on server6). It must now be seen, and correctly
      # judged as not-yet-stale rather than skipped.
      assert run(
               [replica("build_agent", "server6", "ba")],
               [project("build_agent", :self_deploy)],
               [server("server6")],
               [artifact("ba", days_ago(7))]
             ) == []

      assert [%{severity: :warning}] =
               run(
                 [replica("build_agent", "server6", "ba")],
                 [project("build_agent", :self_deploy)],
                 [server("server6")],
                 [artifact("ba", days_ago(20))]
               )
    end

    test "14 days warns, 30 days is critical, just under 14 is silent" do
      p = [project("blog")]
      s = [server("server4")]

      assert run([replica("blog", "server4", "b")], p, s, [artifact("b", days_ago(13))]) == []

      assert [%{severity: :warning}] =
               run([replica("blog", "server4", "b")], p, s, [artifact("b", days_ago(14))])

      assert [%{severity: :critical}] =
               run([replica("blog", "server4", "b")], p, s, [artifact("b", days_ago(30))])
    end
  end

  describe "what must stay silent" do
    test "a bare_metal project is excluded — fusebox has no guest" do
      # It runs on the host, so its openssl is the host's openssl and belongs to
      # HostUpdatesPending. Folding the two together would blunt both.
      assert run(
               [replica("fusebox", "server4", "fb")],
               [project("fusebox", :bare_metal)],
               [server("server4")],
               [artifact("fb", days_ago(90))]
             ) == []
    end

    test "a replica with no artifact row says nothing" do
      # Real: B-383 onboards a post-hoc dependent with no BuildArtifact. Inventing
      # an age here would be worse than silence.
      assert run(
               [replica("blog", "server4", "missing")],
               [project("blog")],
               [server("server4")],
               []
             ) == []
    end

    test "an artifact with no build_finished_at says nothing" do
      assert run(
               [replica("blog", "server4", "b")],
               [project("blog")],
               [server("server4")],
               [%{artifact_hash: "b", build_finished_at: nil}]
             ) == []
    end

    test "a replica whose heartbeat has gone stale is skipped" do
      # Not running: that is HostSilent's problem, and a stale-image line on a
      # dead replica is noise on top of an outage.
      assert run(
               [replica("blog", "server4", "b", heartbeat: DateTime.shift(@now, hour: -1))],
               [project("blog")],
               [server("server4")],
               [artifact("b", days_ago(41))]
             ) == []
    end

    test "a replica that has never heart-beaten is skipped" do
      assert run(
               [replica("blog", "server4", "b", heartbeat: nil)],
               [project("blog")],
               [server("server4")],
               [artifact("b", days_ago(41))]
             ) == []
    end

    test "an unknown project or server is skipped rather than scoped to nil" do
      assert run([replica("ghost", "server4", "b")], [], [server("server4")], [
               artifact("b", days_ago(41))
             ]) == []

      assert run([replica("blog", "ghost", "b")], [project("blog")], [], [
               artifact("b", days_ago(41))
             ]) == []
    end

    test "a nil observed_version is skipped" do
      assert run([replica("blog", "server4", nil)], [project("blog")], [server("server4")], [
               artifact("b", days_ago(41))
             ]) == []
    end
  end

  describe "scope keys" do
    test "each placement gets its own row — example_app runs five" do
      # Each placement carries its own image, so redeploying `ingest` must not
      # resolve `parse`.
      f =
        run(
          [
            replica("example_app", "server4", "mm", placement: "default"),
            replica("example_app", "server4", "mm", placement: "ingest"),
            replica("example_app", "server7", "mm", placement: "parse")
          ],
          [project("example_app", :hot_upgrade)],
          [server("server4"), server("server7")],
          [artifact("mm", days_ago(41))]
        )

      assert f |> Enum.map(& &1.scope_key) |> Enum.sort() ==
               ["server4/example_app", "server4/example_app/ingest", "server7/example_app/parse"]
    end

    test "the scope key is STABLE across deploys" do
      # vm_name embeds the artifact hash. Keying on it would mint a new scope on
      # every release, so an alert could never resolve — it would just be
      # replaced by an identical-looking new one forever.
      a =
        run(
          [replica("blog", "server4", "old", vm_name: "blog-oldoldoldold")],
          [project("blog")],
          [server("server4")],
          [artifact("old", days_ago(41))]
        )

      b =
        run(
          [replica("blog", "server4", "new", vm_name: "blog-newnewnewnew")],
          [project("blog")],
          [server("server4")],
          [artifact("new", days_ago(41))]
        )

      assert hd(a).scope_key == hd(b).scope_key
      # ...while the metadata still names the specific VM and artifact.
      assert hd(a).metadata["vm_name"] != hd(b).metadata["vm_name"]
      assert hd(a).metadata["artifact_hash"] == "old"
    end
  end
end

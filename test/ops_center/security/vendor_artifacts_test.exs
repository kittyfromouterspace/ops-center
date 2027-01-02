defmodule OpsCenter.Security.VendorArtifactsTest do
  @moduledoc """
  B-1483 — the declared vendor-artifact manifest.

  The important test here is `declared_version` against the REAL Ansible
  defaults. `VendorArtifacts` restates pins that live in
  `infrastructure/roles/*/defaults/main.yml`, and duplication that can drift
  silently is the exact failure this programme keeps uncovering — B-1482 was a
  role that had never been applied, B-1479 a host nothing scanned, B-1486 a
  green field on a scraper dead for a month. Every one of them was a claim
  nobody re-checked.

  So the manifest is not trusted, it is fenced: this parses the actual YAML and
  fails the build when the two disagree. Bumping a pin in Ansible without
  bumping it here is then a red pre-commit, not a silently wrong scanner.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.VendorArtifacts

  @roles_dir Path.expand("../../../infrastructure/roles", __DIR__)

  # Deliberately a dumb line-scanner rather than a YAML parser: these are
  # `key: "value"` scalars in defaults files, and adding a YAML dependency to
  # read ten strings would be the more fragile choice.
  defp ansible_pins do
    @roles_dir
    |> Path.join("*/defaults/main.yml")
    |> Path.wildcard()
    |> Enum.flat_map(fn file ->
      file
      |> File.read!()
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/^([a-z0-9_]+):\s*"?([^"#\n]+?)"?\s*$/, line) do
          [_, key, value] -> [{key, String.trim(value)}]
          _ -> []
        end
      end)
    end)
    |> Map.new()
  end

  describe "the manifest matches the Ansible pins" do
    test "infrastructure/roles is where this test thinks it is" do
      # If the layout moves, every assertion below would vacuously pass.
      assert File.dir?(@roles_dir),
             "expected roles at #{@roles_dir} — fix the path, do not delete the test"

      assert map_size(ansible_pins()) > 20
    end

    test "every declared_version equals its Ansible default" do
      pins = ansible_pins()

      for artifact <- VendorArtifacts.all() do
        pinned = Map.get(pins, artifact.ansible_var)

        assert pinned != nil,
               "#{artifact.name}: ansible_var #{artifact.ansible_var} not found in any " <>
                 "roles/*/defaults/main.yml — was the variable renamed?"

        assert pinned == artifact.declared_version,
               "#{artifact.name}: manifest says #{artifact.declared_version}, Ansible says " <>
                 "#{pinned} (#{artifact.ansible_var}). Bump BOTH — a manifest that disagrees " <>
                 "with the pin scans a version nothing runs."
      end
    end
  end

  describe "every copy of the build toolchain default agrees (B-91)" do
    # The build default is written in more places than the role default and
    # the manifest: the build agent's env in `Release`, the guest's first-boot
    # script, and three playbooks. A bump that misses one leaves a build VM
    # installing the old toolchain while the vendor check reports the new one.
    @infra Path.expand("../../../infrastructure", __DIR__)

    @copies [
      {"roles/build_container/files/init-extra.sh", ~r/BUILD_ERLANG_VERSION:=([^}"]+)\}/,
       ~r/BUILD_ELIXIR_VERSION:=([^}"]+)\}/},
      {"playbooks/provision-build-vm.yml", ~r/BUILD_ERLANG_VERSION:-([^}"]+)\}/, ~r/BUILD_ELIXIR_VERSION:-([^}"]+)\}/},
      {"playbooks/refresh-build-agent-env.yml", ~r/build_erlang_version:\s*"([^"]+)"/,
       ~r/build_elixir_version:\s*"([^"]+)"/},
      {"playbooks/update-build-agent-env.yml", ~r/build_erlang_version:\s*"([^"]+)"/,
       ~r/build_elixir_version:\s*"([^"]+)"/}
    ]

    test "the playbooks and the first-boot script carry the role default" do
      pins = ansible_pins()

      for {file, erlang_re, elixir_re} <- @copies do
        body = File.read!(Path.join(@infra, file))

        for {var, re} <- [
              {"build_erlang_version", erlang_re},
              {"build_elixir_version", elixir_re}
            ] do
          found = re |> Regex.scan(body, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

          assert found == [pins[var]],
                 "#{file}: #{var} is #{inspect(found)}, the role default is #{pins[var]}. " <>
                   "Bump every copy together."
        end
      end
    end

    test "the build agent's env carries the role default" do
      pins = ansible_pins()
      config = OpsCenter.Release.build_agent_config()

      assert config["BUILD_ERLANG_VERSION"] == pins["build_erlang_version"]
      assert config["BUILD_ELIXIR_VERSION"] == pins["build_elixir_version"]
    end
  end

  describe "manifest shape" do
    test "names are unique" do
      names = Enum.map(VendorArtifacts.all(), & &1.name)
      assert names == Enum.uniq(names)
    end

    test "nodejs is tracked on the LTS line against the upstream releases feed" do
      node_entries = Enum.filter(VendorArtifacts.all(), &String.starts_with?(&1.name, "nodejs"))

      assert node_entries != []

      assert Enum.uniq(Enum.map(node_entries, & &1.upstream)) == [
               {:github_releases, "nodejs/node"}
             ]

      # Comparing an LTS pin against a newer alpha made currency permanently
      # UNKNOWN, so every node pin tracks its major line.
      assert Enum.all?(node_entries, &(&1.track == {:major, 22}))
    end

    test "B-3232: the Meilisearch upgrade hold is declared with a review date" do
      meili = Enum.find(VendorArtifacts.all(), &(&1.name == "meilisearch"))

      assert %{reason: reason, review_by: %Date{}} = meili.hold
      assert reason =~ "lakehouse"
    end

    test "every artifact declares both a freshness and an advisory source" do
      for a <- VendorArtifacts.all() do
        assert Map.has_key?(a, :upstream), "#{a.name} missing :upstream"
        assert Map.has_key?(a, :advisories), "#{a.name} missing :advisories"
        assert is_boolean(a.in_execution_path?), "#{a.name} must state in_execution_path?"
        assert String.length(a.note) > 0, "#{a.name} must carry a note saying why it matters"
      end
    end

    test "VictoriaLogs points at its OWN repo, not VictoriaMetrics" do
      # Reading VictoriaMetrics' three advisories as VictoriaLogs' would be a
      # confident false positive — same org, same naming convention, different
      # product. Measured 2026-09-10: VictoriaLogs has zero of its own.
      vl = VendorArtifacts.fetch("victorialogs")

      assert vl.upstream == {:github_releases, "VictoriaMetrics/VictoriaLogs"}
      assert vl.advisories == {:github_advisories, "VictoriaMetrics/VictoriaLogs"}
      refute match?({:github_releases, "VictoriaMetrics/VictoriaMetrics"}, vl.upstream)
    end
  end

  describe "partitioning" do
    test "checkable excludes artifacts with no feed at all" do
      names = Enum.map(VendorArtifacts.checkable(), & &1.name)
      refute "tarsnap" in names
      assert "firecracker" in names
    end

    test "unfeedable keeps the no-feed artifacts visible rather than dropping them" do
      # The gap this guards is B-1433's: unchecked must never look like clean.
      names = Enum.map(VendorArtifacts.unfeedable(), & &1.name)
      assert "tarsnap" in names
      # B-3217: CouchDB was removed from the stack, not left as a permanent gap.
      refute "couchdb" in names
    end

    test "nodejs declares NO advisory source, because GitHub would be a false all-clear" do
      # nodejs/node publishes zero repository advisories (verified 2026-09-10) —
      # Node ships security releases via nodejs.org blog posts. Declaring GitHub
      # would return {:ok, []} forever, which the checker reads as "upstream
      # publishes none" and RESOLVES. Half-checked must not read as clean.
      for name <- ["nodejs-build"] do
        a = VendorArtifacts.fetch(name)
        assert a.advisories == :none, "#{name} must not claim a GitHub advisory source"
        assert a.upstream == {:github_releases, "nodejs/node"}, "#{name} freshness still works"
      end
    end

    test "unchecked_axes reports half-covered artifacts that unfeedable cannot see" do
      axes = VendorArtifacts.unchecked_axes()

      # nodejs has freshness but no advisories — invisible at artifact level.
      assert {"nodejs-build", :advisory} in axes
      refute {"nodejs-build", :currency} in axes

      # tarsnap has neither, so both axes are reported. CouchDB left the stack
      # in B-3217 and must not reappear as a half-covered artifact.
      assert {"tarsnap", :currency} in axes
      assert {"tarsnap", :advisory} in axes
      refute Enum.any?(axes, &(elem(&1, 0) == "couchdb"))

      # firecracker is fully covered and must not appear at all.
      refute {"firecracker", :currency} in axes
      refute {"firecracker", :advisory} in axes
    end

    test "checkable and unfeedable partition the manifest exactly" do
      total = length(VendorArtifacts.all())
      assert length(VendorArtifacts.checkable()) + length(VendorArtifacts.unfeedable()) == total
    end
  end

  describe "scope" do
    test "excludes layers another job already owns" do
      names = Enum.map(VendorArtifacts.all(), & &1.name)

      # falco -> FalcoCurrencyCheck (B-1444); haproxy -> apt, so HostPackageScan;
      # fusebox -> we build it, deps covered by DepPackageChecker.
      refute "falco" in names
      refute "haproxy" in names
      refute "fusebox" in names
    end
  end
end

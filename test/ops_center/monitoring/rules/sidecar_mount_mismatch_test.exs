defmodule OpsCenter.Monitoring.Rules.SidecarMountMismatchTest do
  @moduledoc """
  B-1544 — the detector for B-1542.

  The bug it exists for: every example_app sidecar was mounted at `/'/mnt/scratch'`,
  literal quotes included, so a 64 GB volume sat empty while the guest filled a
  16 GB rootfs to 95%. Every existing signal was green throughout.

  The regression fixture below is the real superblock output shape, quotes and
  all — if this rule ever stops firing on it, the detector is back to where the
  fleet was on 2026-09-12.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.SidecarMountMismatch, as: Rule

  @now ~U[2026-09-12 12:00:00Z]
  @device "/dev/zvol/rpool/scratch/example_app_parse"

  defp volume(attrs) do
    Map.merge(
      %{
        "device" => @device,
        "state" => "clean",
        "error_count" => 0,
        "healthy?" => true,
        "last_mounted_on" => "/mnt/scratch",
        "block_count" => 16_777_216,
        "free_blocks" => 15_803_733,
        "block_size" => 4096
      },
      attrs
    )
  end

  defp fact(volumes, attrs \\ %{})

  defp fact(volumes, attrs) do
    Map.merge(
      %{
        server_name: "server7",
        collected_at: DateTime.shift(@now, second: -30),
        volumes: volumes
      },
      attrs
    )
  end

  defp declared(paths \\ [@device]), do: MapSet.new(paths)

  defp findings(facts, decl \\ nil), do: Rule.findings(facts, decl || declared(), @now)
  defp kinds(fs), do: Enum.map(fs, & &1.metadata["finding"])

  describe "malformed?/1 — wrong without needing to know what was right" do
    test "the B-1542 signature: literal quotes in the path" do
      assert Rule.malformed?("/'/mnt/scratch'")
    end

    test "other shell-quoting corruptions of the same family" do
      assert Rule.malformed?("/\"/mnt/scratch\"")
      assert Rule.malformed?("/mnt/scratch with space")
      assert Rule.malformed?("/mnt\\scratch")
    end

    test "a relative path is not a mount point this fleet configures" do
      assert Rule.malformed?("mnt/scratch")
    end

    test "ordinary absolute paths are fine, including the ones in use today" do
      refute Rule.malformed?("/mnt/scratch")
      refute Rule.malformed?("/mnt/cache")
      refute Rule.malformed?("/build")
      refute Rule.malformed?("/")
      # Underscores and dots are perfectly legal in a path.
      refute Rule.malformed?("/mnt/example_app.scratch-1")
    end

    test "a non-binary is never malformed rather than crashing the tick" do
      refute Rule.malformed?(nil)
      refute Rule.malformed?(123)
    end
  end

  describe "the B-1542 regression" do
    test "a sidecar mounted at a quoted path is a CRITICAL finding" do
      fs = findings([fact([volume(%{"last_mounted_on" => "/'/mnt/scratch'"})])])

      assert [f] = fs
      assert f.severity == :critical
      assert f.metadata["finding"] == "malformed_mount_path"
      assert f.metadata["last_mounted_on"] == "/'/mnt/scratch'"
      assert f.message =~ "ROOTFS"
      assert f.scope_key == "#{@device}/server7"
    end

    test "an essentially-empty volume is corroborated, which is the conclusive pair" do
      # 64 GiB volume with almost every block free: nothing is writing here.
      fs =
        findings([
          fact([
            volume(%{
              "last_mounted_on" => "/'/mnt/scratch'",
              "block_count" => 16_777_216,
              "free_blocks" => 16_700_000
            })
          ])
        ])

      assert hd(fs).metadata["corroborated_by_usage"] == true
    end

    test "a malformed mount still fires even when the volume HAS data" do
      # Something wrote to the bogus path. Still wrong, still worth saying.
      fs =
        findings([
          fact([
            volume(%{
              "last_mounted_on" => "/'/mnt/scratch'",
              "block_count" => 16_777_216,
              "free_blocks" => 2_000_000
            })
          ])
        ])

      assert [f] = fs
      assert f.metadata["finding"] == "malformed_mount_path"
      assert f.metadata["corroborated_by_usage"] == false
    end

    test "the post-fix state is clean" do
      # What the fleet looks like after the recreate that resolved B-1542.
      assert findings([fact([volume(%{"last_mounted_on" => "/mnt/scratch"})])]) == []
    end
  end

  describe "never mounted" do
    test "a declared volume with no last-mount record is a warning, not a page" do
      # Legitimately true between provisioning and first boot.
      fs = findings([fact([volume(%{"last_mounted_on" => nil})])])

      assert [f] = fs
      assert f.severity == :warning
      assert f.metadata["finding"] == "never_mounted"
    end
  end

  describe "version skew between the daemon and the control plane" do
    test "a volume fact with NO last_mounted_on key at all is silent" do
      # A fusebox predating B-1544 does not report the field. Reading its absence
      # as "never mounted" would fire on every declared sidecar at once, purely
      # because ops_center deployed first — so the rule says nothing until the
      # host is actually reporting it, and the two repos can land in either order.
      old_shape = %{
        "device" => @device,
        "state" => "clean",
        "error_count" => 0,
        "healthy?" => true
      }

      assert findings([fact([old_shape])]) == []
    end

    test "an EXPLICIT nil still reports never_mounted" do
      # The key is present and null: the host looked and there is no record.
      assert ["never_mounted"] = kinds(findings([fact([volume(%{"last_mounted_on" => nil})])]))
    end
  end

  describe "the declaration fence" do
    test "an UNDECLARED volume is ignored, however odd it looks" do
      # A hand-made zvol is an operator's own business. Default-deny was right
      # for units; here it would page someone for experimenting.
      fs =
        findings(
          [
            fact([
              volume(%{
                "device" => "/dev/zvol/rpool/scratch/someones_test",
                "last_mounted_on" => "/'/x'"
              })
            ])
          ],
          declared()
        )

      assert fs == []
    end

    test "a volume with no device at all is ignored rather than guessed at" do
      assert findings([fact([volume(%{"device" => nil})])]) == []
    end

    test "declared_sidecars/1 collects project-level AND per-placement paths" do
      projects = [
        %{sidecar_path: "/dev/zvol/hot/coding_agent", composition: []},
        %{sidecar_path: nil, composition: nil},
        # A composed project declares one per entry (B-872), which is the shape
        # example_app actually uses — reading only the project level finds nothing.
        %{
          sidecar_path: nil,
          composition: [
            %{"name" => "default", "sidecar_path" => nil},
            %{"name" => "parse", "sidecar_path" => @device},
            %{"name" => "build", "sidecar_path" => "/dev/zvol/rpool/scratch/example_app_build"}
          ]
        }
      ]

      decl = Rule.declared_sidecars(projects)

      assert MapSet.member?(decl, "/dev/zvol/hot/coding_agent")
      assert MapSet.member?(decl, @device)
      assert MapSet.member?(decl, "/dev/zvol/rpool/scratch/example_app_build")
      refute MapSet.member?(decl, nil)
      assert MapSet.size(decl) == 3
    end
  end

  describe "freshness" do
    test "a stale host fact does not speak" do
      # A frozen row would keep this lit about a VM that has since been recreated
      # — which is exactly how B-1542 got fixed.
      stale =
        fact([volume(%{"last_mounted_on" => "/'/mnt/scratch'"})], %{
          collected_at: DateTime.shift(@now, hour: -1)
        })

      assert findings([stale]) == []
    end

    test "a fact with no timestamp does not speak either" do
      assert findings([fact([volume(%{"last_mounted_on" => "/'/x'"})], %{collected_at: nil})]) ==
               []
    end
  end

  describe "shape tolerance" do
    test "atom-keyed volumes from the fusebox shape are read the same as JSON ones" do
      # Facts arrive as JSON (string keys) through the DB, but arrive as atoms
      # when read straight off the daemon. Both must work or the rule is right
      # in tests and blind in production.
      atom_volume = %{
        device: @device,
        state: "clean",
        error_count: 0,
        last_mounted_on: "/'/mnt/scratch'",
        block_count: 16_777_216,
        free_blocks: 16_700_000,
        block_size: 4096
      }

      assert ["malformed_mount_path"] = kinds(findings([fact([atom_volume])]))
    end

    test "a host reporting no volumes at all is silent" do
      assert findings([fact([])]) == []
      assert findings([fact(nil)]) == []
    end

    test "missing block counts leave usage unknown rather than claiming empty" do
      fs =
        findings([
          fact([
            volume(%{"last_mounted_on" => "/'/x'", "block_count" => nil, "free_blocks" => nil})
          ])
        ])

      assert hd(fs).metadata["corroborated_by_usage"] == nil
      assert hd(fs).metadata["used_bytes"] == nil
    end
  end

  describe "multi-host" do
    test "each (device, server) gets its own scoped finding" do
      facts = [
        fact([volume(%{"last_mounted_on" => "/'/mnt/scratch'"})], %{server_name: "server7"}),
        fact([volume(%{"last_mounted_on" => "/'/mnt/scratch'"})], %{server_name: "server6"})
      ]

      scopes = facts |> findings() |> Enum.map(& &1.scope_key) |> Enum.sort()

      assert scopes == ["#{@device}/server6", "#{@device}/server7"]
    end
  end
end

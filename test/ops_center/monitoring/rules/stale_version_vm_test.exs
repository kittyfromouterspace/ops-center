defmodule OpsCenter.Monitoring.Rules.StaleVersionVmTest do
  @moduledoc """
  B-1060 — a VM running at a hash nobody wants.

  The case that motivated it: server4 ran `example-app-28e541028927` and
  `other-app-1b9962ee92b7` for 12 h and 40 h after both projects had
  converged onto newer hashes, with every replica row reporting converged
  because the surviving VM of the same placement overwrites the leaked one's
  heartbeat.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.StaleVersionVm

  @desired "3404719744b9944d327df09383fdbde61f65385de3d96db130364ba9448020fe"
  @old "28e541028927923cfeb06eeceb36a2793c424eb5f3535d8b70ce778a4bbc2222"
  @now ~U[2026-08-11 10:00:00Z]

  defp vm(name, attrs \\ %{}) do
    Map.merge(
      %{
        "server" => "server4",
        "vm_name" => name,
        "project" => "example_app",
        "registered" => true,
        "heartbeating" => true,
        "pid" => 12_345
      },
      attrs
    )
  end

  defp desired(map \\ %{"example_app" => @desired}), do: map

  defp swap(attrs) do
    Map.merge(
      %{
        project_id: "p-example-app",
        target_version: @desired,
        previous_version: @old,
        ended_at: nil
      },
      Map.new(attrs)
    )
  end

  defp slugs, do: %{"p-example-app" => "example_app"}

  describe "findings_for/3" do
    test "a VM at the desired version is not a finding" do
      vms = [vm("example-app-3404719744b9")]
      assert StaleVersionVm.findings_for(vms, desired(), %{}) == []
    end

    test "a VM at a hash nobody wants, beside a current one, IS a finding" do
      [f] =
        StaleVersionVm.findings_for(
          [vm("example-app-28e541028927"), vm("example-app-3404719744b9")],
          desired(),
          %{}
        )

      assert f.severity == :warning
      assert f.scope_key == "example-app-28e541028927/server4"
      assert f.metadata["observed_hash"] == "28e541028927"
      assert f.metadata["desired_version"] == @desired
      assert f.message =~ "neither the desired version"
    end

    test "both VMs of one placement are seen — the whole point" do
      # This is what replica_states cannot represent: the new VM's heartbeat
      # overwrites the old one's in the single row for the placement, so the row
      # reads converged while both run. Kernel truth has both.
      vms = [vm("example-app-3404719744b9"), vm("example-app-28e541028927")]

      assert [f] = StaleVersionVm.findings_for(vms, desired(), %{})
      assert f.metadata["observed_hash"] == "28e541028927"
    end

    test "placement-suffixed names are matched on their hash, not their shape" do
      vms = [vm("example-app-ingest-28e541028927"), vm("example-app-ingest-3404719744b9")]

      assert [f] = StaleVersionVm.findings_for(vms, desired(), %{})
      assert f.scope_key == "example-app-ingest-28e541028927/server4"
    end

    test "an excused hash (a swap is entitled to it) is silent" do
      excused = %{"example_app" => MapSet.new(["28e541028927"])}
      vms = [vm("example-app-28e541028927"), vm("example-app-3404719744b9")]
      assert StaleVersionVm.findings_for(vms, desired(), excused) == []
    end

    # B-1883: 2026-10-10 other_app. server5 was held at the old version by
    # the rolling gate while server4 swapped; its ONLY VM was flagged "leaked",
    # an agent recycled it, and the rollout deadlocked on one serving VM.
    test "a host's only VM of a placement at an old hash is not a leak (rolling hold)" do
      vms = [
        vm("other-app-b3ad5362e8e5", %{
          "project" => "other_app",
          "server" => "server5"
        }),
        vm("other-app-58d53a6c6ace", %{
          "project" => "other_app",
          "server" => "server4"
        })
      ]

      desired = %{"other_app" => "58d53a6c6ace" <> String.duplicate("0", 52)}
      assert StaleVersionVm.findings_for(vms, desired, %{}) == []
    end

    test "a current VM of a DIFFERENT placement on the host does not make a leak" do
      vms = [vm("example-app-ingest-28e541028927"), vm("example-app-3404719744b9")]
      assert StaleVersionVm.findings_for(vms, desired(), %{}) == []
    end

    test "an old VM beside only an excused (swap-target) VM is still a leak" do
      excused = %{"example_app" => MapSet.new(["aaaaaaaaaaaa"])}
      vms = [vm("example-app-28e541028927"), vm("example-app-aaaaaaaaaaaa")]
      assert [f] = StaleVersionVm.findings_for(vms, desired(), excused)
      assert f.metadata["observed_hash"] == "28e541028927"
    end

    test "a VM with no version suffix is not this rule's business" do
      # chat-vm and pool-* VMs are not version-addressed; UndeclaredVm and
      # ManagedServiceDown own them.
      vms = [vm("chat-vm", %{"project" => "chat-vm"}), vm("pool-web-1")]
      assert StaleVersionVm.findings_for(vms, desired(), %{}) == []
    end

    test "an unregistered VM is left to UndeclaredVm" do
      vms = [vm("example-app-28e541028927", %{"registered" => false})]
      assert StaleVersionVm.findings_for(vms, desired(), %{}) == []
    end

    test "a project with no desired_version yet is never called stale" do
      # A project that has never built says nothing about whether a running VM
      # is wrong. Alerting here would fire on every fresh onboarding.
      assert StaleVersionVm.findings_for(
               [vm("example-app-28e541028927")],
               %{"example_app" => nil},
               %{}
             ) ==
               []
    end

    test "a VM whose project has no intent row at all is skipped" do
      assert StaleVersionVm.findings_for([vm("example-app-28e541028927")], %{}, %{}) == []
    end

    test "an unavailable scan yields nothing, never a fleet of orphans" do
      # One RPC timeout must not render as "everything is leaked".
      assert StaleVersionVm.findings_for(:unavailable, desired(), %{}) == []
    end

    test "one finding per leaked VM, across projects and hosts" do
      vms = [
        vm("example-app-28e541028927"),
        vm("example-app-3404719744b9"),
        vm("other-app-1b9962ee92b7", %{
          "project" => "other_app",
          "server" => "server4"
        }),
        vm("other-app-5c02caad8383", %{
          "project" => "other_app",
          "server" => "server4"
        }),
        vm("example-app-3404719744b9", %{"server" => "server5"}),
        # alone on its host at an old hash: not yet deployed, not leaked
        vm("example-app-28e541028927", %{"server" => "server7"})
      ]

      desired = %{"example_app" => @desired, "other_app" => "5c02caad8383aaaa"}

      assert vms
             |> StaleVersionVm.findings_for(desired, %{})
             |> Enum.map(& &1.scope_key)
             |> Enum.sort() ==
               [
                 "example-app-28e541028927/server4",
                 "other-app-1b9962ee92b7/server4"
               ]
    end
  end

  describe "excused_by_slug/3 — what a swap is entitled to run" do
    test "an OPEN swap excuses both its target and the VM it is replacing" do
      excused = StaleVersionVm.excused_by_slug([swap(%{})], slugs(), @now)

      assert MapSet.member?(excused["example_app"], "28e541028927")
      assert MapSet.member?(excused["example_app"], "3404719744b9")
    end

    test "a swap that ended recently still excuses — drain runs up to an hour" do
      # rollout_strategy: :drain_when_idle holds the outgoing VM for up to
      # max_drain_seconds (3600). The grace has to clear that or every slow
      # deploy ends in a false alert.
      ended = swap(%{ended_at: DateTime.shift(@now, minute: -30)})
      excused = StaleVersionVm.excused_by_slug([ended], slugs(), @now)

      assert MapSet.member?(excused["example_app"], "28e541028927")
    end

    test "a swap that ended long ago excuses nothing — that is the leak" do
      # The live other_app case: previous_version still running 40 h after
      # its swap closed.
      ended = swap(%{ended_at: DateTime.shift(@now, hour: -40)})

      assert StaleVersionVm.excused_by_slug([ended], slugs(), @now) == %{}
    end

    test "the grace boundary sits past the 60-minute force-reap" do
      just_inside = swap(%{ended_at: DateTime.shift(@now, minute: -89)})
      just_outside = swap(%{ended_at: DateTime.shift(@now, minute: -91)})

      assert StaleVersionVm.excused_by_slug([just_inside], slugs(), @now) != %{}
      assert StaleVersionVm.excused_by_slug([just_outside], slugs(), @now) == %{}
    end

    test "a swap for an unknown project is dropped rather than mis-attributed" do
      orphan_swap = swap(%{project_id: "p-vanished"})
      assert StaleVersionVm.excused_by_slug([orphan_swap], slugs(), @now) == %{}
    end

    test "excuses from several swaps of one project union together" do
      swaps = [
        swap(%{previous_version: @old}),
        swap(%{target_version: "aaaaaaaaaaaabbbb", previous_version: nil})
      ]

      excused = StaleVersionVm.excused_by_slug(swaps, slugs(), @now)

      assert MapSet.equal?(
               excused["example_app"],
               MapSet.new(["28e541028927", "3404719744b9", "aaaaaaaaaaaa"])
             )
    end
  end
end

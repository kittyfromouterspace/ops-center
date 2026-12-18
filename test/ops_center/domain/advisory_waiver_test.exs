defmodule OpsCenter.Domain.AdvisoryWaiverTest do
  @moduledoc """
  A recorded "not affected" for one advisory. cloak 1.1.4's EEF-CVE-2026-95105
  is AES-CTR only and every fleet app uses AES-GCM, yet the agent re-acked the
  same five alerts every week because a 7-day ack was the only tool.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.AdvisoryWaiver
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.DependencyFreshnessCheck
  alias OpsCenter.Jobs.VendorArtifactCheck

  @reason "every app uses Cloak AES.GCM; the advisory is AES.CTR only"

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{
        package_name: "cloak",
        advisory_id: "EEF-CVE-2026-95105",
        reason: @reason,
        review_by: Date.add(Date.utc_today(), 90)
      },
      overrides
    )
  end

  describe "waive" do
    test "an admin records a waiver, and it is active" do
      admin = Factory.create!(:admin, %{})
      assert {:ok, w} = AdvisoryWaiver.waive(attrs(), actor: admin)
      assert w.created_by_email == to_string(admin.email)

      assert [%{id: id}] = AdvisoryWaiver.active!(actor: admin)
      assert id == w.id
    end

    test "a non-admin cannot waive" do
      user = Factory.create!(:user, %{})
      assert {:error, %Ash.Error.Forbidden{}} = AdvisoryWaiver.waive(attrs(), actor: user)
    end

    test "a waiver must say why" do
      assert {:error, _} = AdvisoryWaiver.waive(attrs(%{reason: "n/a"}), authorize?: false)
      assert {:error, _} = AdvisoryWaiver.waive(Map.delete(attrs(), :reason), authorize?: false)
    end

    test "a waiver must come up for review, within the cap" do
      too_far = Date.add(Date.utc_today(), AdvisoryWaiver.max_review_days() + 1)
      assert {:error, _} = AdvisoryWaiver.waive(attrs(%{review_by: too_far}), authorize?: false)

      assert {:error, _} =
               AdvisoryWaiver.waive(attrs(%{review_by: Date.utc_today()}), authorize?: false)

      assert {:error, _} =
               AdvisoryWaiver.waive(Map.delete(attrs(), :review_by), authorize?: false)
    end

    test "a lapsed waiver is no longer active" do
      Ash.Seed.seed!(AdvisoryWaiver, attrs(%{review_by: Date.add(Date.utc_today(), -1)}))
      assert AdvisoryWaiver.active!(authorize?: false) == []
    end
  end

  describe "waived?/4" do
    test "matches package + advisory, for every project or the named one" do
      all = [%{package_name: "cloak", advisory_id: "EEF-CVE-2026-95105", project_slug: nil}]
      one = [%{package_name: "braces", advisory_id: "GHSA-vfj7-8cjw-p6xm", project_slug: "blog"}]

      assert AdvisoryWaiver.waived?(all, "cloak", "EEF-CVE-2026-95105", "example_app")
      refute AdvisoryWaiver.waived?(all, "cloak", "EEF-CVE-2099-1", "example_app")
      refute AdvisoryWaiver.waived?(all, "cloak_ecto", "EEF-CVE-2026-95105", "example_app")

      assert AdvisoryWaiver.waived?(one, "braces", "GHSA-vfj7-8cjw-p6xm", "blog")
      refute AdvisoryWaiver.waived?(one, "braces", "GHSA-vfj7-8cjw-p6xm", "other_app")
    end
  end

  describe "the dependency sweep" do
    defp advisory(pkg, id), do: %{package_name: pkg, version: "1.1.4", ecosystem: :elixir, ghsa_id: id}

    test "drops a waived advisory but keeps the other one on the same package" do
      pairs = MapSet.new([{"cloak", "1.1.4", :elixir}])
      waivers = [%{package_name: "cloak", advisory_id: "EEF-CVE-2026-95105", project_slug: nil}]

      kept =
        DependencyFreshnessCheck.applicable_advisories(
          [advisory("cloak", "EEF-CVE-2026-95105"), advisory("cloak", "GHSA-other")],
          pairs,
          waivers,
          "ops_center"
        )

      assert Enum.map(kept, & &1.ghsa_id) == ["GHSA-other"]
    end

    test "with no waivers nothing is dropped" do
      pairs = MapSet.new([{"cloak", "1.1.4", :elixir}])

      assert [_] =
               DependencyFreshnessCheck.applicable_advisories(
                 [advisory("cloak", "EEF-CVE-2026-95105")],
                 pairs,
                 [],
                 "ops_center"
               )
    end
  end

  describe "vendor advisories" do
    test "a waiver on the artifact name clears a vendor advisory (firecracker 1.8.0)" do
      waivers = [
        %{package_name: "firecracker", advisory_id: "GHSA-776c-mpj7-jm3r", project_slug: nil}
      ]

      artifact = %{name: "firecracker"}

      assert VendorArtifactCheck.vendor_waived?(waivers, artifact, %{
               ghsa_id: "GHSA-776c-mpj7-jm3r"
             })

      refute VendorArtifactCheck.vendor_waived?(waivers, artifact, %{
               ghsa_id: "GHSA-36j2-f825-qvgc"
             })

      refute VendorArtifactCheck.vendor_waived?(waivers, %{name: "erlang"}, %{
               ghsa_id: "GHSA-776c-mpj7-jm3r"
             })

      refute VendorArtifactCheck.vendor_waived?(waivers, artifact, %{ghsa_id: nil})
    end
  end
end

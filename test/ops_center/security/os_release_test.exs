defmodule OpsCenter.Security.OsReleaseTest do
  @moduledoc """
  B-2728 — `HostFact.os_release` normalised to
  `%{"name" => "debian"|"ubuntu", "version_id", "codename"}`, so the host scan
  routes feeds on the distro rather than on a codename it happens to recognise.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.OsRelease

  describe "normalize/1" do
    test "a Debian 13 report keeps its version and gains a lowercase name" do
      assert {:ok, %{"name" => "debian", "version_id" => "13", "codename" => "trixie"}} =
               OsRelease.normalize(%{
                 "id" => "debian",
                 "version_id" => "13",
                 "codename" => "trixie"
               })
    end

    test "an explicit name wins, case-insensitively, under either key" do
      assert {:ok, %{"name" => "ubuntu"}} =
               OsRelease.normalize(%{
                 "name" => "Ubuntu",
                 "version_id" => "26.04",
                 "codename" => "resolute"
               })

      assert {:ok, %{"name" => "debian"}} =
               OsRelease.normalize(%{
                 "ID" => "debian",
                 "VERSION_ID" => "13",
                 "VERSION_CODENAME" => "trixie"
               })
    end

    test "Debian's pretty NAME resolves to its id" do
      assert {:ok, %{"name" => "debian"}} =
               OsRelease.normalize(%{
                 "name" => "Debian GNU/Linux",
                 "version_id" => "13",
                 "codename" => "trixie"
               })
    end

    test "atom keys (the fusebox RPC shape) are accepted" do
      assert {:ok, %{"name" => "debian", "codename" => "trixie", "version_id" => "13"}} =
               OsRelease.normalize(%{distro: "debian", codename: "trixie", version_id: "13"})
    end

    test "a legacy report without a name is inferred ONLY from a known Ubuntu codename" do
      assert {:ok, %{"name" => "ubuntu"}} =
               OsRelease.normalize(%{"codename" => "resolute", "version_id" => "26.04"})

      assert {:ok, %{"name" => "ubuntu"}} =
               OsRelease.normalize(%{"codename" => "noble", "version_id" => "24.04"})
    end

    test "a legacy Debian codename without a name is inferred too" do
      assert {:ok, %{"name" => "debian"}} =
               OsRelease.normalize(%{"codename" => "trixie", "version_id" => "13"})
    end

    test "an unknown distro fails closed — guessing would check the wrong feed" do
      assert {:error, {:unsupported_distro, "fedora"}} =
               OsRelease.normalize(%{"id" => "fedora", "version_id" => "41", "codename" => ""})

      assert {:error, :unknown_distro} = OsRelease.normalize(%{"codename" => "zesty-mystery"})
    end

    test "no codename is an error, whatever the distro" do
      assert {:error, :no_codename} =
               OsRelease.normalize(%{"id" => "debian", "version_id" => "13"})

      assert {:error, :no_codename} = OsRelease.normalize(%{})
      assert {:error, :no_codename} = OsRelease.normalize(nil)
    end
  end

  describe "osv_ecosystem/1" do
    test "Ubuntu keys on the full VERSION_ID, Debian on the major release" do
      assert OsRelease.osv_ecosystem(%{"name" => "ubuntu", "version_id" => "26.04"}) ==
               {:ok, "Ubuntu:26.04"}

      assert OsRelease.osv_ecosystem(%{"name" => "debian", "version_id" => "13"}) ==
               {:ok, "Debian:13"}

      assert OsRelease.osv_ecosystem(%{"name" => "debian", "version_id" => "13.2"}) ==
               {:ok, "Debian:13"}
    end

    test "no version_id is an error, not a guess" do
      assert {:error, :no_version_id} =
               OsRelease.osv_ecosystem(%{"name" => "debian", "version_id" => nil})
    end
  end

  describe "normalize_for_storage/1 — ingest never drops what the host sent" do
    test "a resolvable report is stored normalised" do
      assert %{"name" => "debian", "version_id" => "13", "codename" => "trixie"} =
               OsRelease.normalize_for_storage(%{
                 "id" => "debian",
                 "version_id" => "13",
                 "codename" => "trixie"
               })
    end

    test "an unresolvable report is stored as sent, so the scan can still refuse it loudly" do
      raw = %{"id" => "fedora", "codename" => "x"}
      assert OsRelease.normalize_for_storage(raw) == raw
    end
  end
end

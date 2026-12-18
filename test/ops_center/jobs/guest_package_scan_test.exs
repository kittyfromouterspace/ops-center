defmodule OpsCenter.Jobs.GuestPackageScanTest do
  @moduledoc """
  B-1071 — parsing the guest OS inventory.

  Lines below are real `apk info -v` output from a running example_app VM on
  2026-09-07. The parsing is the whole risk: apk prints `<name>-<version>-r<rel>`
  with no delimiter, and package names contain hyphens freely
  (`ca-certificates-bundle`, `imagemagick-jpeg`, `alpine-baselayout-data`). A
  naive split on "-" mangles roughly a third of the inventory, and a mangled name
  is not a loud failure — it is a silent OSV miss that reads as "no advisories".
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.GuestPackageScan

  describe "parse_apk/1 against real apk output" do
    test "simple name" do
      assert GuestPackageScan.parse_apk("musl-1.2.5-r9") == [{"musl", "1.2.5-r9"}]
    end

    test "hyphenated names keep every segment" do
      # The cases a naive String.split("-") gets wrong.
      assert GuestPackageScan.parse_apk("acl-libs-2.3.2-r1") == [{"acl-libs", "2.3.2-r1"}]

      assert GuestPackageScan.parse_apk("ca-certificates-bundle-20260413-r0") ==
               [{"ca-certificates-bundle", "20260413-r0"}]

      assert GuestPackageScan.parse_apk("alpine-baselayout-data-3.6.8-r1") ==
               [{"alpine-baselayout-data", "3.6.8-r1"}]

      assert GuestPackageScan.parse_apk("imagemagick-jpeg-7.1.1.41-r0") ==
               [{"imagemagick-jpeg", "7.1.1.41-r0"}]
    end

    test "a name ending in a digit is not confused for the version" do
      assert GuestPackageScan.parse_apk("libx11-1.8.7-r0") == [{"libx11", "1.8.7-r0"}]
      assert GuestPackageScan.parse_apk("python3-3.12.11-r0") == [{"python3", "3.12.11-r0"}]
    end

    test "the project-declared extras parse correctly" do
      # From example_app/packages — installed into the rootfs, so they appear here
      # alongside the base image. These are precisely what prebake-time capture
      # would have missed.
      assert GuestPackageScan.parse_apk("poppler-utils-24.02.0-r2") == [
               {"poppler-utils", "24.02.0-r2"}
             ]

      assert GuestPackageScan.parse_apk("rsync-3.5.0-r0") == [{"rsync", "3.5.0-r0"}]

      assert GuestPackageScan.parse_apk("imagemagick-7.1.1.41-r0") == [
               {"imagemagick", "7.1.1.41-r0"}
             ]
    end

    test "a whole listing, in order" do
      listing = """
      acl-libs-2.3.2-r1
      alpine-release-3.21.7-r0
      apk-tools-2.14.6-r3
      """

      assert GuestPackageScan.parse_apk(listing) == [
               {"acl-libs", "2.3.2-r1"},
               {"alpine-release", "3.21.7-r0"},
               {"apk-tools", "2.14.6-r3"}
             ]
    end

    test "junk lines are skipped, not guessed at" do
      assert GuestPackageScan.parse_apk("") == []

      assert GuestPackageScan.parse_apk("WARNING: opening from cache\nmusl-1.2.5-r9") == [
               {"musl", "1.2.5-r9"}
             ]

      assert GuestPackageScan.parse_apk(nil) == []
    end
  end

  describe "alpine_series/1" do
    test "truncates to the MINOR series, which is how OSV indexes Alpine" do
      # Guests report 3.21.7; OSV publishes against Alpine:v3.21. Querying the
      # patch level matches nothing at all, and silently.
      assert GuestPackageScan.alpine_series("3.21.7") == "3.21"
      assert GuestPackageScan.alpine_series("3.21.7\n") == "3.21"
      assert GuestPackageScan.alpine_series("3.20") == "3.20"
    end

    test "nil for anything unparseable rather than a guess" do
      assert GuestPackageScan.alpine_series(nil) == nil
    end
  end
end

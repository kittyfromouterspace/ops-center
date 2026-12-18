defmodule OpsCenterWeb.HelpersTest do
  use ExUnit.Case, async: true

  alias OpsCenterWeb.Helpers

  describe "format_datetime/1" do
    test "returns dashes for nil" do
      assert Helpers.format_datetime(nil) == "---"
    end

    test "formats a DateTime" do
      {:ok, dt, _} = DateTime.from_iso8601("2026-03-10T14:30:00Z")
      result = Helpers.format_datetime(dt)

      assert result == "2026-03-10 14:30"
    end
  end

  describe "format_bytes/1" do
    test "returns dashes for nil" do
      assert Helpers.format_bytes(nil) == "---"
    end

    test "formats bytes" do
      assert Helpers.format_bytes(500) == "500 B"
    end

    test "formats kilobytes" do
      assert Helpers.format_bytes(2048) == "2.0 KB"
    end

    test "formats megabytes" do
      assert Helpers.format_bytes(5_242_880) == "5.0 MB"
    end

    test "formats gigabytes" do
      assert Helpers.format_bytes(2_147_483_648) == "2.0 GB"
    end

    test "returns dashes for non-integer" do
      assert Helpers.format_bytes("not a number") == "---"
    end
  end

  describe "mission_name/2" do
    test "returns dashes for nil project_id" do
      assert Helpers.mission_name(nil, %{}) == "---"
    end

    test "returns project name when found" do
      project = %{name: "My Project"}
      projects_by_id = %{"abc" => project}

      assert Helpers.mission_name("abc", projects_by_id) == "My Project"
    end

    test "returns Unknown when project not found" do
      assert Helpers.mission_name("missing-id", %{}) == "Unknown"
    end
  end
end

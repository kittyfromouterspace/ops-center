defmodule OpsCenter.ReleaseChannel.VersionsTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ReleaseChannel.Versions

  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)
  @c String.duplicate("c", 40)

  defp tags(map), do: map

  describe "newest/3" do
    test "picks the newest stable version tagged in every repo, above the current one" do
      t =
        tags(%{
          "ops_center" => %{"v1.1.9" => @a, "v1.2.0" => @b, "v1.10.0" => @c},
          "fusebox" => %{"v1.1.9" => @a, "v1.2.0" => @b, "v1.10.0" => @c},
          "build_agent" => %{"v1.2.0" => @b, "v1.10.0" => @c}
        })

      assert {"v1.10.0", %{"ops_center" => @c, "fusebox" => @c, "build_agent" => @c}} =
               Versions.newest(t, "v1.1.9", :stable)
    end

    test "a version missing in one repo waits" do
      t =
        tags(%{
          "ops_center" => %{"v1.2.0" => @b, "v1.3.0" => @c},
          "fusebox" => %{"v1.2.0" => @b, "v1.3.0" => @c},
          "build_agent" => %{"v1.2.0" => @b}
        })

      assert {"v1.2.0", _} = Versions.newest(t, "v1.1.9", :stable)
    end

    test "nothing newer than current is nil" do
      t = tags(%{"ops_center" => %{"v1.1.9" => @a, "v1.1.8" => @b}})
      assert nil == Versions.newest(t, "v1.1.9", :stable)
    end

    test "release candidates only on the candidate channel" do
      t = tags(%{"ops_center" => %{"v1.2.0-rc.1" => @a}, "fusebox" => %{"v1.2.0-rc.1" => @a}})

      assert nil == Versions.newest(t, "v1.1.9", :stable)
      assert {"v1.2.0-rc.1", _} = Versions.newest(t, "v1.1.9", :candidate)
    end

    test "a final release beats its own candidates" do
      t = tags(%{"ops_center" => %{"v1.2.0-rc.2" => @a, "v1.2.0" => @b}})
      assert {"v1.2.0", _} = Versions.newest(t, "v1.1.9", :candidate)
    end

    test "names that are not plain version tags are ignored" do
      t =
        tags(%{"ops_center" => %{"v2" => @a, "latest" => @a, "v1.2.0-beta" => @a, "1.3.0" => @a}})

      assert nil == Versions.newest(t, "v1.1.9", :candidate)
    end

    test "an unparseable current version means nothing is offered" do
      t = tags(%{"ops_center" => %{"v1.2.0" => @a}})
      assert nil == Versions.newest(t, "main", :stable)
      assert nil == Versions.newest(t, nil, :stable)
    end

    test "no repos means nothing" do
      assert nil == Versions.newest(%{}, "v1.1.9", :stable)
    end

    test "the off channel offers nothing" do
      t = tags(%{"ops_center" => %{"v1.2.0" => @a}})
      assert nil == Versions.newest(t, "v1.1.9", :off)
    end
  end

  describe "breaking_migrations?/1" do
    test "a Migrations: breaking line in the tag message" do
      assert Versions.breaking_migrations?("OpsCenter 1.2.0\n\nMigrations: breaking\n")
      assert Versions.breaking_migrations?("OpsCenter 1.2.0\nmigrations:   Breaking")
      refute Versions.breaking_migrations?("OpsCenter 1.2.0\n\nMigrations: compatible\n")
      refute Versions.breaking_migrations?("not breaking anything")
      refute Versions.breaking_migrations?(nil)
    end
  end

  describe "compare/2" do
    test "orders by semantic version" do
      assert Versions.compare("v1.10.0", "v1.9.0") == :gt
      assert Versions.compare("v1.2.0-rc.1", "v1.2.0") == :lt
      assert Versions.compare("v1.2.0", "v1.2.0") == :eq
    end
  end
end

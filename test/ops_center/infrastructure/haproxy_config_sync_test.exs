defmodule OpsCenter.Infrastructure.HAProxyConfigSyncTest do
  @moduledoc """
  B-604: `map_pairs/1` splits every project domain into an EXACT map pair or a
  WILDCARD (suffix) pair — `*.x` → `.x` for HAProxy `map_end`, so the fleet's
  `*.llf.sh` / `*.otherapp.example` subdomains route like the file model's
  `-m end .x`. A domainless project (e.g. fusebox) yields nothing (B-600).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.HAProxyConfigSync, as: Sync

  defp project(slug, domain, domains \\ []), do: %{slug: slug, domain: domain, domains: domains}

  test "classify_domain: wildcard → suffix key, else exact (downcased)" do
    assert Sync.classify_domain("*.llf.sh") == {:wildcard, ".llf.sh"}
    assert Sync.classify_domain("*.OtherApp.Example") == {:wildcard, ".otherapp.example"}
    assert Sync.classify_domain("ExampleApp.org") == {:exact, "exampleapp.org"}
  end

  test "map_pairs splits exact + wildcard across a mixed project" do
    projects = [
      project("other_app", "otherapp.example", ["*.otherapp.example", "llf.sh", "*.llf.sh"]),
      project("example_app", "ExampleApp.org", ["api.exampleapp.org"])
    ]

    %{exact: exact, wildcard: wild} = Sync.map_pairs(projects)

    assert {"otherapp.example", "be_other_app"} in exact
    assert {"llf.sh", "be_other_app"} in exact
    assert {"exampleapp.org", "be_example_app"} in exact
    assert {"api.exampleapp.org", "be_example_app"} in exact

    assert {".otherapp.example", "be_other_app"} in wild
    assert {".llf.sh", "be_other_app"} in wild
    # no wildcard leaked into exact and vice-versa
    refute Enum.any?(exact, fn {k, _} -> String.starts_with?(k, "*") end)
    refute Enum.any?(wild, fn {k, _} -> not String.starts_with?(k, ".") end)
  end

  test "a domainless project (fusebox) yields no pairs — no phantom entry" do
    %{exact: exact, wildcard: wild} =
      Sync.map_pairs([project("ops_center", "ops-center.example.org"), project("fusebox", nil)])

    assert exact == [{"ops-center.example.org", "be_ops_center"}]
    assert wild == []
    refute Enum.any?(exact, fn {_d, be} -> be == "be_fusebox" end)
  end

  test "empty-string domain is dropped" do
    %{exact: exact} = Sync.map_pairs([project("blog", "", ["blog.example"])])
    assert exact == [{"blog.example", "be_blog"}]
  end

  test "no projects → empty maps" do
    assert Sync.map_pairs([]) == %{exact: [], wildcard: []}
  end
end

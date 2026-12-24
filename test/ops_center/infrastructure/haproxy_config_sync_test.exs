defmodule OpsCenter.Infrastructure.HAProxyConfigSyncTest do
  @moduledoc """
  B-604: `map_pairs/1` splits every project domain into an EXACT map pair or a
  WILDCARD (suffix) pair — `*.x` → `.x` for HAProxy `map_end`, so the fleet's
  `*.llf.sh` / `*.otherapp.example` subdomains route like the file model's
  `-m end .x`. A domainless project (e.g. fusebox) yields nothing (B-600).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.HAProxyConfigSync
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

  describe "B-14: a map write the edge can't take" do
    @t0 1_000_000

    test "the first file-system failure warns once and waits 5 minutes" do
      assert {:warn_once, entry} =
               Sync.map_sync_step(
                 nil,
                 {:error, :eacces},
                 @t0
               )

      assert entry.reason == :eacces
      assert entry.retry_at_ms == @t0 + 300_000

      assert {:quiet, entry2} =
               Sync.map_sync_step(
                 entry,
                 {:error, :eacces},
                 @t0 + 300_000
               )

      assert entry2.retry_at_ms == @t0 + 600_000

      assert Sync.map_sync_due?(entry, @t0 + 299_999) ==
               false

      assert Sync.map_sync_due?(entry, @t0 + 300_000)
      assert Sync.map_sync_due?(nil, @t0)
    end

    test "success after a failure logs once and clears; success alone is silent" do
      {:warn_once, entry} =
        Sync.map_sync_step(nil, {:error, :enoent}, @t0)

      assert {:recovered, nil} =
               Sync.map_sync_step(entry, :ok, @t0 + 1)

      assert {:ok, nil} = Sync.map_sync_step(nil, :ok, @t0)
    end

    test "an RPC or other error still warns every time and marks nothing" do
      assert {:warn, nil} =
               Sync.map_sync_step(
                 nil,
                 {:badrpc, :nodedown},
                 @t0
               )

      assert {:warn, nil} =
               Sync.map_sync_step(
                 nil,
                 {:error, :timeout},
                 @t0
               )
    end
  end
end

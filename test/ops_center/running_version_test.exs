defmodule OpsCenter.RunningVersionTest do
  @moduledoc """
  B-5229: the running release (tag + commit) for the sidebar, from the
  artifact this VM runs.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Factory
  alias OpsCenter.RunningVersion

  defp hash(prefix), do: String.pad_trailing(prefix, 64, "0")
  defp commit(prefix), do: String.pad_trailing(prefix, 40, "c")

  defp artifact!(project, attrs) do
    BuildArtifact.create!(Map.merge(%{project_id: project.id, status: :ready}, attrs),
      authorize?: false
    )
  end

  describe "short_hash/1" do
    test "ARTIFACT_HASH wins, cut to 12 hex" do
      env = %{
        "ARTIFACT_HASH" => "f57d0e03452eabcdef",
        "RELEASE_NODE" => "ops_center_aaaaaaaaaaaa@10.0.0.1"
      }

      assert RunningVersion.short_hash(env) == "f57d0e03452e"
    end

    test "otherwise from RELEASE_NODE <slug>_<hash12>@ip" do
      assert RunningVersion.short_hash(%{"RELEASE_NODE" => "ops_center_f57d0e03452e@10.10.1.60"}) ==
               "f57d0e03452e"
    end

    test "nil without either, or with something that is not hex" do
      assert RunningVersion.short_hash(%{}) == nil
      assert RunningVersion.short_hash(%{"ARTIFACT_HASH" => "not-a-hash"}) == nil
      assert RunningVersion.short_hash(%{"RELEASE_NODE" => "ops_center@10.0.0.1"}) == nil
    end
  end

  describe "resolve/1" do
    test "a tagged artifact gives its tag and commit" do
      project = Factory.create!(:project)

      artifact!(project, %{
        artifact_hash: hash("f57d0e03452e"),
        source_ref: commit("9c46699f"),
        release_tag: "v1.1.33"
      })

      assert RunningVersion.resolve("f57d0e03452e") ==
               %{tag: "v1.1.33", commit: commit("9c46699f"), artifact: "f57d0e03452e"}
    end

    test "the tagged row wins over a mirrored copy of the same artifact" do
      source = Factory.create!(:project)
      mirror = Factory.create!(:project)
      artifact!(mirror, %{artifact_hash: hash("abcdef012345"), source_ref: commit("1111")})

      artifact!(source, %{
        artifact_hash: hash("abcdef012345"),
        source_ref: commit("1111"),
        release_tag: "v2.0.0"
      })

      assert %{tag: "v2.0.0"} = RunningVersion.resolve("abcdef012345")
    end

    test "an untagged artifact gives the commit only" do
      project = Factory.create!(:project)
      artifact!(project, %{artifact_hash: hash("0123456789ab"), source_ref: commit("deadbeef")})

      assert RunningVersion.resolve("0123456789ab") ==
               %{tag: nil, commit: commit("deadbeef"), artifact: "0123456789ab"}
    end

    test "an unknown hash keeps the artifact; no hash gives nothing" do
      assert RunningVersion.resolve("999999999999") == %{
               tag: nil,
               commit: nil,
               artifact: "999999999999"
             }

      assert RunningVersion.resolve(nil) == %{tag: nil, commit: nil, artifact: nil}
    end
  end

  describe "label/1" do
    test "tag and short commit" do
      assert RunningVersion.label(%{
               tag: "v1.1.33",
               commit: commit("9c46699f"),
               artifact: "f57d0e03452e"
             }) ==
               "v1.1.33 · 9c46699f"
    end

    test "falls back to the commit, then the artifact, then dev" do
      assert RunningVersion.label(%{tag: nil, commit: commit("deadbeef"), artifact: "x"}) ==
               "deadbeef"

      assert RunningVersion.label(%{tag: nil, commit: nil, artifact: "f57d0e03452e"}) ==
               "artifact f57d0e03452e"

      assert RunningVersion.label(%{tag: nil, commit: nil, artifact: nil}) == "dev"
    end
  end

  describe "current/0" do
    setup do
      previous = System.get_env("ARTIFACT_HASH")
      RunningVersion.reset_cache()

      on_exit(fn ->
        if previous,
          do: System.put_env("ARTIFACT_HASH", previous),
          else: System.delete_env("ARTIFACT_HASH")

        RunningVersion.reset_cache()
      end)
    end

    test "reads the running artifact and caches the answer" do
      project = Factory.create!(:project)

      row =
        artifact!(project, %{
          artifact_hash: hash("c0ffee000001"),
          source_ref: commit("12345678"),
          release_tag: "v9.9.9"
        })

      System.put_env("ARTIFACT_HASH", hash("c0ffee000001"))
      assert %{tag: "v9.9.9"} = RunningVersion.current()

      # Cached: a later change is not read again inside the TTL.
      Ash.destroy!(row, authorize?: false)
      assert %{tag: "v9.9.9"} = RunningVersion.current()
    end
  end
end

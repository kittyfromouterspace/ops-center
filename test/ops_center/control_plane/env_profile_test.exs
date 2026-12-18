defmodule OpsCenter.ControlPlane.EnvProfileTest do
  # async: false — exercises :project_env_profiles application config.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Factory

  setup do
    prev = Application.get_env(:ops_center, :project_env_profiles)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :project_env_profiles, prev),
        else: Application.delete_env(:ops_center, :project_env_profiles)
    end)

    :ok
  end

  defp slug, do: "app-#{System.unique_integer([:positive])}"

  test "a profiled project gets its pinned role, Meilisearch env, extra env and heart beat" do
    s = slug()

    Application.put_env(:ops_center, :project_env_profiles, %{
      s => %{
        role: "ingest",
        meilisearch: true,
        heart_beat_timeout: 300,
        env: %{"EXAMPLE_FEED_URL" => "https://feed.example.org/bulk"}
      }
    })

    env = EnvBuilder.build_map(Factory.create!(:project, %{slug: s, port: 4000}), "server1")

    assert env["APP_ROLE"] == "ingest"
    refute Map.has_key?(env, "APP_CAPS")
    assert env["MEILISEARCH_HOST"] =~ ":7700"
    assert env["MEILISEARCH_SNAPSHOT_ENABLED"] == "true"
    assert env["EXAMPLE_FEED_URL"] == "https://feed.example.org/bulk"
    assert env["HEART_BEAT_TIMEOUT"] == "300"
  end

  test "a profile without meilisearch gets no Meilisearch env" do
    s = slug()
    Application.put_env(:ops_center, :project_env_profiles, %{s => %{role: "web"}})

    env = EnvBuilder.build_map(Factory.create!(:project, %{slug: s, port: 4000}), "server1")

    assert env["APP_ROLE"] == "web"
    refute Map.has_key?(env, "MEILISEARCH_HOST")
    assert env["HEART_BEAT_TIMEOUT"] == "30"
  end

  test "without a profile no role, Meilisearch or legacy env is emitted" do
    Application.delete_env(:ops_center, :project_env_profiles)

    env = EnvBuilder.build_map(Factory.create!(:project, %{slug: slug(), port: 4000}), "server1")

    refute Map.has_key?(env, "APP_ROLE")
    refute Map.has_key?(env, "MEILISEARCH_HOST")
    refute Enum.any?(Map.keys(env), &String.starts_with?(&1, "INPI_"))
  end
end

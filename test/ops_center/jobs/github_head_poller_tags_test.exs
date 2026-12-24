defmodule OpsCenter.Jobs.GitHubHeadPollerTagsTest do
  @moduledoc """
  B-5301: the release channel pins the platform projects by setting their
  `branch` to the release tag. A tag has no `refs/heads/…`, so polling it
  failed every 5 minutes on every release-channel install.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubToken
  alias OpsCenter.Jobs.GitHubHeadPoller

  require Logger

  @stub __MODULE__.GitHub

  setup do
    previous_http = Application.fetch_env(:ops_center, :github_http_opts)
    previous_pause = Application.fetch_env(:ops_center, :github_head_poll_pause_ms)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)
    Application.put_env(:ops_center, :github_head_poll_pause_ms, 0)
    GitHubToken.reset_cache()

    on_exit(fn ->
      restore(:github_http_opts, previous_http)
      restore(:github_head_poll_pause_ms, previous_pause)
      GitHubToken.reset_cache()
    end)

    :ok =
      OpsCenter.Domain.Secret.set_secret("github", "access_token", "gho_test", "test", authorize?: false)

    test_pid = self()

    # Branch heads exist; tags have no refs/heads entry (GitHub answers 404).
    Req.Test.stub(@stub, fn conn ->
      send(test_pid, {:polled, conn.request_path})

      if conn.request_path =~ ~r{/git/ref/heads/v\d} do
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})
      else
        Req.Test.json(conn, %{"object" => %{"sha" => String.duplicate("a", 40)}})
      end
    end)

    :ok
  end

  defp restore(k, {:ok, v}), do: Application.put_env(:ops_center, k, v)
  defp restore(k, :error), do: Application.delete_env(:ops_center, k)

  defp pinned_platform_project!(repo, tag) do
    project = Factory.create!(:project, %{repo: repo, branch: "main"})

    project
    |> Ash.Changeset.for_update(:adopt_as_system, %{branch: tag})
    |> Ash.update!(authorize?: false)
  end

  test "a platform project pinned to a release tag is not polled" do
    pinned_platform_project!("https://github.com/acme/platform-core.git", "v1.2.3")
    pinned_platform_project!("https://github.com/acme/platform-host.git", "v1.2.4-rc.1")
    Factory.create!(:project, %{repo: "git@github.com:acme/app.git", branch: "main"})

    # The clean run logs at info; the suite's logger level is :warning.
    Logger.put_module_level(GitHubHeadPoller, :info)
    on_exit(fn -> Logger.delete_module_level(GitHubHeadPoller) end)

    log = capture_log([level: :info], fn -> GitHubHeadPoller.perform(%Oban.Job{}) end)

    assert log =~ "checked 1 project(s), 0 failed"
    assert_received {:polled, "/repos/acme/app/git/ref/heads/main"}
    refute_received {:polled, "/repos/acme/platform-core" <> _}
    refute_received {:polled, "/repos/acme/platform-host" <> _}
  end

  test "an app project on a branch that looks like a version is still polled" do
    Factory.create!(:project, %{repo: "git@github.com:acme/app.git", branch: "v2.0.0"})

    capture_log(fn -> GitHubHeadPoller.perform(%Oban.Job{}) end)

    assert_received {:polled, "/repos/acme/app/git/ref/heads/v2.0.0"}
  end
end

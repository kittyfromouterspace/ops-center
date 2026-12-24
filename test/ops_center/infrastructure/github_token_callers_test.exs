defmodule OpsCenter.Infrastructure.GitHubTokenCallersTest do
  @moduledoc """
  B-5293: the callers of the GitHub token say so when GitHub refuses it,
  instead of failing quietly (the head poller used to store the error per
  project and log success; setup returned a bare step error).
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Infrastructure.GitHubProvisioner
  alias OpsCenter.Infrastructure.GitHubToken
  alias OpsCenter.Jobs.GitHubHeadPoller

  @stub __MODULE__.GitHub

  setup do
    previous_http = Application.fetch_env(:ops_center, :github_http_opts)
    previous_report = Application.fetch_env(:ops_center, :github_token_report)
    previous_client = Application.fetch_env(:ops_center, GitHubClient)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)

    test_pid = self()
    Application.put_env(:ops_center, :github_token_report, &send(test_pid, {:findings, &1}))
    GitHubToken.reset_cache()

    on_exit(fn ->
      restore(:github_http_opts, previous_http)
      restore(:github_token_report, previous_report)
      restore(GitHubClient, previous_client)
      GitHubToken.reset_cache()
    end)

    :ok = Secret.set_secret("github", "access_token", "gho_dead", "test", authorize?: false)
    :ok
  end

  defp restore(k, {:ok, v}), do: Application.put_env(:ops_center, k, v)
  defp restore(k, :error), do: Application.delete_env(:ops_center, k)

  defp stub_status(status) do
    Req.Test.stub(@stub, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"message" => "Bad credentials"})
    end)
  end

  describe "head poller" do
    test "every project refused: one alert, and the log counts the failures" do
      Factory.create!(:project, %{repo: "git@github.com:acme/one.git", branch: "main"})
      stub_status(401)

      log = capture_log(fn -> GitHubHeadPoller.perform(%Oban.Job{}) end)

      assert log =~ "checked 1 project(s), 1 failed"
      assert_received {:findings, [%{metadata: %{"source" => "head_poller", "status" => 401}}]}
      refute log =~ "gho_dead"
    end

    test "other errors do not raise the alert" do
      Factory.create!(:project, %{repo: "git@github.com:acme/one.git", branch: "main"})
      stub_status(404)

      capture_log(fn -> GitHubHeadPoller.perform(%Oban.Job{}) end)
      refute_received {:findings, _}
    end
  end

  describe "provisioner setup" do
    test "a refused token is its own error and raises the alert" do
      project = Factory.create!(:project, %{repo: "git@github.com:acme/web-app.git"})
      stub_status(401)

      capture_log(fn ->
        assert GitHubProvisioner.setup(project) == {:error, :github_token_rejected}
      end)

      assert_received {:findings, [%{metadata: %{"source" => "provisioner"}}]}
    end

    test "connected means a credential is stored" do
      assert GitHubProvisioner.github_connected?()
    end
  end

  describe "OAuth exchange" do
    test "an expiring token is warned about, without the token" do
      Application.put_env(:ops_center, GitHubClient, client_id: "cid", client_secret: "csecret")

      Req.Test.stub(@stub, fn conn ->
        Req.Test.json(conn, %{
          "access_token" => "ghu_expiring",
          "scope" => "",
          "expires_in" => 28_800,
          "refresh_token" => "ghr_refresh"
        })
      end)

      log =
        capture_log(fn ->
          assert {:ok, "ghu_expiring", ""} = GitHubClient.exchange_code_for_token("code")
        end)

      assert log =~ "expires in 28800 s"
      refute log =~ "ghu_expiring"
      refute log =~ "ghr_refresh"
    end
  end
end

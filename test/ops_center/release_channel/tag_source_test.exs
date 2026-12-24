defmodule OpsCenter.ReleaseChannel.TagSourceTest do
  # B-41: a stored GitHub token that GitHub refuses must not stop release
  # discovery. The platform repos are public, so the request is retried without
  # it, and an alert says the token needs reconnecting.
  use ExUnit.Case, async: false

  alias OpsCenter.Monitoring.Rules.GithubTokenRejected, as: Rule
  alias OpsCenter.ReleaseChannel.TagSource.GitHub

  @stub __MODULE__.Stub
  @path "/repos/acme/platform/git/matching-refs/tags/v"
  @refs [%{"ref" => "refs/tags/v1.0.0", "object" => %{"type" => "tag", "sha" => "abc"}}]

  setup do
    previous = Application.get_env(:ops_center, :release_tag_req_options)
    Application.put_env(:ops_center, :release_tag_req_options, plug: {Req.Test, @stub})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ops_center, :release_tag_req_options, previous),
        else: Application.delete_env(:ops_center, :release_tag_req_options)
    end)

    test_pid = self()
    on_rejected = fn status -> send(test_pid, {:rejected, status}) end
    %{on_rejected: on_rejected}
  end

  # with_token / without_token: the status to answer for each kind of request
  defp stub(with_token, without_token) do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      auth = Plug.Conn.get_req_header(conn, "authorization")
      send(test_pid, {:call, auth})
      status = if auth == [], do: without_token, else: with_token
      body = if status == 200, do: @refs, else: %{"message" => "Bad credentials"}

      conn
      |> Plug.Conn.put_status(status)
      |> Req.Test.json(body)
    end)
  end

  test "an accepted token: one call, no alert", %{on_rejected: cb} do
    stub(200, 200)
    assert {:ok, @refs} = GitHub.request(@path, "good-token", cb)
    assert_received {:call, ["Bearer good-token"]}
    refute_received {:call, _}
    refute_received {:rejected, _}
  end

  test "a refused token: retried without it, and the rejection reported", %{on_rejected: cb} do
    stub(401, 200)
    assert {:ok, @refs} = GitHub.request(@path, "stale-token", cb)
    assert_received {:call, ["Bearer stale-token"]}
    assert_received {:call, []}
    assert_received {:rejected, 401}
  end

  test "401 without a token stays an error and is not retried", %{on_rejected: cb} do
    stub(200, 401)
    assert {:error, {:http, 401}} = GitHub.request(@path, nil, cb)
    assert_received {:call, []}
    refute_received {:call, _}
    refute_received {:rejected, _}
  end

  test "refused with and without the token: error, rejection still reported", %{on_rejected: cb} do
    stub(401, 401)
    assert {:error, {:http, 401}} = GitHub.request(@path, "stale-token", cb)
    assert_received {:rejected, 401}
  end

  test "other errors with a token are not retried", %{on_rejected: cb} do
    stub(404, 200)
    assert {:error, {:http, 404}} = GitHub.request(@path, "good-token", cb)
    assert_received {:call, ["Bearer good-token"]}
    refute_received {:call, _}
    refute_received {:rejected, _}
  end

  describe "the alert" do
    test "a warning about the stored token, without the token in it" do
      finding = Rule.finding(401)
      assert finding.rule_module == Rule
      assert finding.severity == :warning
      assert finding.scope_key == "github/access_token"
      assert finding.message =~ "reconnect GitHub"
      assert finding.metadata["status"] == 401
      assert Rule.runbook_path() == "github-token-rejected.md"
      assert Rule.event_ttl_ms() == to_timeout(hour: 1)
    end

    test "its runbook exists" do
      assert File.exists?(Path.join("infrastructure/runbooks", Rule.runbook_path()))
    end
  end
end

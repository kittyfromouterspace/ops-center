defmodule OpsCenter.Integrations.CodingAgentTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Integrations.CodingAgent

  @stub __MODULE__.Stub
  @keys [
    :coding_agent_url,
    :coding_agent_token,
    :coding_agent_http_opts,
    :coding_agent_forward_caller_credential
  ]

  setup do
    saved = Enum.map(@keys, &{&1, Application.fetch_env(:ops_center, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:ops_center, key, value)
        {key, :error} -> Application.delete_env(:ops_center, key)
      end)
    end)

    Enum.each(@keys, &Application.delete_env(:ops_center, &1))
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @stub})
    :ok
  end

  defp capture_headers do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      send(test_pid, {:headers, conn.req_headers})
      Req.Test.json(conn, %{cards: [], recent: []})
    end)
  end

  describe "not configured" do
    test "every call refuses without touching the network" do
      Req.Test.stub(@stub, fn _conn -> flunk("no request may be made when unconfigured") end)

      refute CodingAgent.configured?()
      assert {:error, :not_configured} = CodingAgent.gate_cards("Bearer user-key")
      assert {:error, :not_configured} = CodingAgent.gate_history("Bearer user-key")
      assert {:error, :not_configured} = CodingAgent.pulse("Bearer user-key")

      assert {:error, :not_configured} =
               CodingAgent.resolve_gate("a1", "approved", "Bearer user-key")
    end

    test "a blank URL counts as not configured" do
      Application.put_env(:ops_center, :coding_agent_url, "")
      refute CodingAgent.configured?()
    end
  end

  describe "configured" do
    setup do
      Application.put_env(:ops_center, :coding_agent_url, "http://coding-agent.test")
      Application.put_env(:ops_center, :coding_agent_token, "service-token")
      :ok
    end

    test "authenticates with the dedicated credential, never the caller's" do
      capture_headers()

      assert {:ok, []} = CodingAgent.gate_cards("Bearer user-key")
      assert_received {:headers, headers}

      assert {"authorization", "Bearer service-token"} in headers
      refute Enum.any?(headers, fn {_k, v} -> String.contains?(v, "user-key") end)
    end

    test "resolve_gate sends the dedicated credential too" do
      capture_headers()

      assert :ok = CodingAgent.resolve_gate("a1", "approved", "Bearer user-key")
      assert_received {:headers, headers}
      assert {"authorization", "Bearer service-token"} in headers
      refute Enum.any?(headers, fn {_k, v} -> String.contains?(v, "user-key") end)
    end

    test "legacy caller-credential forwarding is opt-in" do
      Application.put_env(:ops_center, :coding_agent_forward_caller_credential, true)
      capture_headers()

      assert {:ok, []} = CodingAgent.gate_cards("Bearer user-key")
      assert_received {:headers, headers}
      assert {"x-opscenter-key", "user-key"} in headers
    end
  end
end

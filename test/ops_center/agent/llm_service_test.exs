defmodule OpsCenter.Agent.LlmServiceTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.LlmService
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  describe "wire-format parsing" do
    test "parse_anthropic_completion/1 splits text and tool_use blocks" do
      resp = %{
        "content" => [
          %{"type" => "text", "text" => "let me check"},
          %{
            "type" => "tool_use",
            "id" => "tu_1",
            "name" => "list_servers",
            "input" => %{"limit" => 5}
          }
        ]
      }

      assert %{text: "let me check", tool_calls: [call]} =
               LlmService.parse_anthropic_completion(resp)

      assert call == %{id: "tu_1", name: "list_servers", arguments: %{"limit" => 5}}
    end

    test "parse_openai_completion/1 decodes tool_calls with JSON-string arguments" do
      resp = %{
        "choices" => [
          %{
            "message" => %{
              "content" => nil,
              "tool_calls" => [
                %{
                  "id" => "call_1",
                  "function" => %{"name" => "list_servers", "arguments" => ~s({"limit":5})}
                }
              ]
            }
          }
        ]
      }

      assert %{text: "", tool_calls: [call]} = LlmService.parse_openai_completion(resp)
      assert call == %{id: "call_1", name: "list_servers", arguments: %{"limit" => 5}}
    end

    test "parse_openai_completion/1 returns plain text when no tool calls" do
      resp = %{"choices" => [%{"message" => %{"content" => "all good"}}]}
      assert %{text: "all good", tool_calls: []} = LlmService.parse_openai_completion(resp)
    end
  end

  describe "tool loop" do
    setup do
      admin = Factory.create!(:admin)
      Secret.set_secret("llm", "primary_api_key", "test-key", "test", actor: admin)
      tools = AshAi.exposed_tools(otp_app: :ops_center, tools: [:list_servers], actor: admin)
      %{admin: admin, tools: tools}
    end

    test "executes a read-only tool and threads its result back to the model", %{
      admin: admin,
      tools: tools
    } do
      Factory.create!(:server, %{name: "server-tooltest"})
      test_pid = self()

      complete_fn = fn messages ->
        send(test_pid, {:convo, messages})

        if Enum.any?(messages, &(&1[:role] == "tool_results")) do
          {:ok, %{text: "final answer", tool_calls: []}}
        else
          {:ok, %{text: "", tool_calls: [%{id: "call_1", name: "list_servers", arguments: %{}}]}}
        end
      end

      assert {:ok, "final answer"} =
               LlmService.chat([%{role: "user", content: "list servers"}],
                 tools: tools,
                 actor: admin,
                 complete_fn: complete_fn
               )

      # The second completion call must have seen the executed tool's real output.
      results_convo =
        Enum.find(receive_all_convos(), fn msgs ->
          Enum.any?(msgs, &(&1[:role] == "tool_results"))
        end)

      assert results_convo
      tool_msg = Enum.find(results_convo, &(&1[:role] == "tool_results"))
      [result] = tool_msg.results
      assert result.name == "list_servers"
      assert result.content =~ "server-tooltest"
    end

    test "a tool call outside the allowlist returns a tool error and runs no action", %{
      admin: admin,
      tools: tools
    } do
      test_pid = self()

      complete_fn = fn messages ->
        send(test_pid, {:convo, messages})

        if Enum.any?(messages, &(&1[:role] == "tool_results")) do
          {:ok, %{text: "done", tool_calls: []}}
        else
          # drain_server is a mutating tool — never passed into the loop registry.
          {:ok, %{text: "", tool_calls: [%{id: "call_1", name: "drain_server", arguments: %{}}]}}
        end
      end

      assert {:ok, "done"} =
               LlmService.chat([%{role: "user", content: "stop a vm"}],
                 tools: tools,
                 actor: admin,
                 complete_fn: complete_fn
               )

      results_convo =
        Enum.find(receive_all_convos(), fn msgs ->
          Enum.any?(msgs, &(&1[:role] == "tool_results"))
        end)

      tool_msg = Enum.find(results_convo, &(&1[:role] == "tool_results"))
      [result] = tool_msg.results
      assert result.content =~ "not available"
    end

    test "bounded loop stops if the model never returns a final answer", %{
      admin: admin,
      tools: tools
    } do
      complete_fn = fn _messages ->
        {:ok, %{text: "", tool_calls: [%{id: "loop", name: "list_servers", arguments: %{}}]}}
      end

      assert {:error, :tool_iteration_limit} =
               LlmService.chat([%{role: "user", content: "spin"}],
                 tools: tools,
                 actor: admin,
                 complete_fn: complete_fn,
                 max_tool_iterations: 3
               )
    end
  end

  # Drain all {:convo, msgs} the stub sent during a loop run.
  defp receive_all_convos(acc \\ []) do
    receive do
      {:convo, msgs} -> receive_all_convos([msgs | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end

defmodule OpsCenter.Agent.LlmService do
  @moduledoc """
  LLM abstraction layer that reads credentials from the Secret store
  and routes requests to Anthropic, OpenAI, OpenRouter, Z.AI, or DeepSeek APIs.
  """

  alias OpsCenter.Domain.Secret

  require Logger

  @anthropic_url "https://api.anthropic.com/v1/messages"
  @openai_url "https://api.openai.com/v1/chat/completions"
  @openrouter_url "https://openrouter.ai/api/v1/chat/completions"
  @zai_url "https://api.z.ai/api/paas/v4/chat/completions"
  @deepseek_url "https://api.deepseek.com/chat/completions"

  # Default cap on tool-call round trips before we force a stop. Read-only Q&A
  # converges well within this; the cap exists so a confused model can't loop.
  @max_tool_iterations 6

  @doc """
  Send a chat completion request to the configured LLM provider.

  Messages should be a list of `%{role: role, content: content}` maps.
  Returns `{:ok, response_text}` or `{:error, reason}`.

  ## Tool use (B-251)

  Pass `tools:` (a list of `%AshAi.Tool{}` structs, e.g. from
  `AshAi.exposed_tools/1`) and `actor:` to enable a function-calling loop. The
  agent may call the supplied tools to fetch live read-only state; each call is
  executed through `AshAi.Tools.execute/3` scoped to `actor`, and only tools in
  the supplied list can run (a hallucinated or out-of-list name returns a tool
  error, never an action). With no `tools:` this is a plain single-shot
  completion, unchanged.
  """
  def chat(messages, opts \\ []) do
    with {:ok, config} <- primary_config() do
      case Keyword.get(opts, :tools, []) do
        [] -> call_provider(config.provider, config, messages, opts)
        tools when is_list(tools) -> run_tool_loop(config, messages, tools, opts)
      end
    end
  end

  @doc "Check if the primary LLM is configured with valid credentials."
  def configured? do
    case primary_config() do
      {:ok, _} -> true
      _ -> false
    end
  end

  @doc "Send a tiny completion request through the configured primary LLM."
  def check do
    chat([%{role: "user", content: "Reply with exactly: ok"}],
      max_tokens: 16,
      receive_timeout: 30_000
    )
  end

  defp primary_config do
    api_key = get_secret("primary_api_key")
    provider = get_secret("primary_provider") || "anthropic"
    model = normalize_model(provider, get_secret("primary_model") || default_model(provider))
    base_url = get_secret("primary_base_url")

    if api_key do
      {:ok, %{provider: provider, api_key: api_key, model: model, base_url: base_url}}
    else
      {:error, :not_configured}
    end
  end

  defp default_model("anthropic"), do: "claude-fable-5"
  defp default_model("openai"), do: "gpt-5.5"
  defp default_model("openrouter"), do: "anthropic/claude-fable-5"
  defp default_model("zai"), do: "glm-5.2"
  defp default_model("deepseek"), do: "deepseek-v4-pro"
  defp default_model(_), do: "claude-fable-5"

  defp normalize_model(provider, model)
       when provider in ["anthropic", "openai", "openrouter", "zai", "deepseek"] and is_binary(model) do
    String.downcase(model)
  end

  defp normalize_model(_provider, model), do: model

  defp call_provider("anthropic", config, messages, opts) do
    {system_msg, user_messages} = extract_system_message(messages)

    body =
      maybe_add_system(
        %{
          model: config.model,
          max_tokens: Keyword.get(opts, :max_tokens, 4096),
          messages: format_anthropic_messages(user_messages)
        },
        system_msg
      )

    url = config.base_url || @anthropic_url

    case Req.post(url,
           json: body,
           headers: [
             {"x-api-key", config.api_key},
             {"anthropic-version", "2023-06-01"},
             {"content-type", "application/json"}
           ],
           receive_timeout: Keyword.get(opts, :receive_timeout, 120_000)
         ) do
      {:ok, %{status: 200, body: %{"content" => [%{"text" => text} | _]}}} ->
        {:ok, text}

      {:ok, %{status: status, body: body}} ->
        Logger.warning("Anthropic API error: status=#{status} body=#{inspect(body)}")
        {:error, {:api_error, status, body}}

      {:error, reason} ->
        Logger.warning("Anthropic API request failed: #{inspect(reason)}")
        {:error, {:request_failed, reason}}
    end
  end

  defp call_provider(provider, config, messages, opts) when provider in ["openai", "openrouter", "zai", "deepseek"] do
    body = %{
      model: config.model,
      messages: format_openai_messages(messages),
      max_tokens: Keyword.get(opts, :max_tokens, 4096)
    }

    default_url =
      case provider do
        "openai" -> @openai_url
        "openrouter" -> @openrouter_url
        "zai" -> @zai_url
        "deepseek" -> @deepseek_url
      end

    url = config.base_url || default_url

    case Req.post(url,
           json: body,
           headers: [
             {"authorization", "Bearer #{config.api_key}"},
             {"accept-language", "en-US,en"},
             {"content-type", "application/json"}
           ],
           receive_timeout: Keyword.get(opts, :receive_timeout, 120_000)
         ) do
      {:ok, %{status: 200, body: %{"choices" => [%{"message" => %{"content" => text}} | _]}}} ->
        {:ok, text}

      {:ok, %{status: status, body: body}} ->
        Logger.warning("#{provider} API error: status=#{status} body=#{inspect(body)}")
        {:error, {:api_error, status, body}}

      {:error, reason} ->
        Logger.warning("#{provider} API request failed: #{inspect(reason)}")
        {:error, {:request_failed, reason}}
    end
  end

  defp call_provider(provider, _config, _messages, _opts) do
    {:error, {:unsupported_provider, provider}}
  end

  # --- Tool-calling loop (B-251) ---------------------------------------------

  defp run_tool_loop(config, messages, tools, opts) do
    registry = Map.new(tools, fn tool -> {to_string(tool.name), tool} end)
    schemas = Enum.map(tools, &tool_schema/1)
    context = [actor: Keyword.get(opts, :actor)]
    max_iter = Keyword.get(opts, :max_tool_iterations, @max_tool_iterations)

    complete_fn =
      Keyword.get(opts, :complete_fn, fn convo ->
        provider_completion(config.provider, config, convo, schemas, opts)
      end)

    tool_loop(messages, registry, context, complete_fn, max_iter)
  end

  defp tool_loop(_messages, _registry, _context, _complete_fn, 0), do: {:error, :tool_iteration_limit}

  defp tool_loop(messages, registry, context, complete_fn, remaining) do
    case complete_fn.(messages) do
      {:ok, %{tool_calls: []} = resp} ->
        {:ok, resp.text}

      {:ok, %{tool_calls: calls, text: text}} ->
        results = Enum.map(calls, &run_one_tool(&1, registry, context))
        assistant = %{role: "assistant", content: text, tool_calls: calls}
        tool_msg = %{role: "tool_results", results: results}

        tool_loop(
          messages ++ [assistant, tool_msg],
          registry,
          context,
          complete_fn,
          remaining - 1
        )

      {:error, _} = err ->
        err
    end
  end

  defp run_one_tool(%{id: id, name: name} = call, registry, context) do
    content =
      case Map.fetch(registry, name) do
        {:ok, tool} ->
          case AshAi.Tools.execute(tool, call.arguments || %{}, context) do
            {:ok, json_result, _raw} -> encode_tool_result(json_result)
            {:error, error} -> encode_tool_result(%{"error" => error})
          end

        :error ->
          encode_tool_result(%{"error" => "tool #{name} is not available"})
      end

    %{id: id, name: name, content: content}
  end

  defp encode_tool_result(result) when is_binary(result), do: result
  defp encode_tool_result(result), do: Jason.encode!(result)

  defp tool_schema(tool) do
    %{
      name: to_string(tool.name),
      description: tool.description || "",
      parameters: AshAi.Tools.parameter_schema(tool)
    }
  end

  defp provider_completion("anthropic", config, messages, schemas, opts) do
    {system_msg, user_messages} = extract_system_message(messages)

    body =
      maybe_add_system(
        %{
          model: config.model,
          max_tokens: Keyword.get(opts, :max_tokens, 4096),
          messages: format_anthropic_messages(user_messages),
          tools: Enum.map(schemas, &anthropic_tool/1)
        },
        system_msg
      )

    url = config.base_url || @anthropic_url

    case Req.post(url,
           json: body,
           headers: [
             {"x-api-key", config.api_key},
             {"anthropic-version", "2023-06-01"},
             {"content-type", "application/json"}
           ],
           receive_timeout: Keyword.get(opts, :receive_timeout, 120_000)
         ) do
      {:ok, %{status: 200, body: resp}} ->
        {:ok, parse_anthropic_completion(resp)}

      {:ok, %{status: status, body: resp}} ->
        Logger.warning("Anthropic API error (tools): status=#{status} body=#{inspect(resp)}")
        {:error, {:api_error, status, resp}}

      {:error, reason} ->
        Logger.warning("Anthropic API request failed (tools): #{inspect(reason)}")
        {:error, {:request_failed, reason}}
    end
  end

  defp provider_completion(provider, config, messages, schemas, opts)
       when provider in ["openai", "openrouter", "zai", "deepseek"] do
    body = %{
      model: config.model,
      messages: format_openai_messages(messages),
      max_tokens: Keyword.get(opts, :max_tokens, 4096),
      tools: Enum.map(schemas, &openai_tool/1)
    }

    default_url =
      case provider do
        "openai" -> @openai_url
        "openrouter" -> @openrouter_url
        "zai" -> @zai_url
        "deepseek" -> @deepseek_url
      end

    url = config.base_url || default_url

    case Req.post(url,
           json: body,
           headers: [
             {"authorization", "Bearer #{config.api_key}"},
             {"accept-language", "en-US,en"},
             {"content-type", "application/json"}
           ],
           receive_timeout: Keyword.get(opts, :receive_timeout, 120_000)
         ) do
      {:ok, %{status: 200, body: resp}} ->
        {:ok, parse_openai_completion(resp)}

      {:ok, %{status: status, body: resp}} ->
        Logger.warning("#{provider} API error (tools): status=#{status} body=#{inspect(resp)}")
        {:error, {:api_error, status, resp}}

      {:error, reason} ->
        Logger.warning("#{provider} API request failed (tools): #{inspect(reason)}")
        {:error, {:request_failed, reason}}
    end
  end

  defp provider_completion(provider, _config, _messages, _schemas, _opts) do
    {:error, {:unsupported_provider, provider}}
  end

  @doc false
  # Public for testing the wire-format parse without an HTTP round trip.
  def parse_anthropic_completion(resp) do
    content = resp["content"] || []

    text =
      content
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map_join("", &(&1["text"] || ""))

    tool_calls =
      content
      |> Enum.filter(&(&1["type"] == "tool_use"))
      |> Enum.map(fn block ->
        %{id: block["id"], name: block["name"], arguments: block["input"] || %{}}
      end)

    %{text: text, tool_calls: tool_calls}
  end

  @doc false
  def parse_openai_completion(resp) do
    message =
      case resp["choices"] do
        [%{"message" => message} | _] -> message
        _ -> %{}
      end

    tool_calls =
      Enum.map(message["tool_calls"] || [], fn call ->
        %{
          id: call["id"],
          name: get_in(call, ["function", "name"]),
          arguments: decode_tool_arguments(get_in(call, ["function", "arguments"]))
        }
      end)

    %{text: message["content"] || "", tool_calls: tool_calls}
  end

  defp decode_tool_arguments(args) when is_map(args), do: args

  defp decode_tool_arguments(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} -> decoded
      _ -> %{}
    end
  end

  defp decode_tool_arguments(_), do: %{}

  defp anthropic_tool(%{name: name, description: description, parameters: parameters}) do
    %{name: name, description: description, input_schema: parameters}
  end

  defp openai_tool(%{name: name, description: description, parameters: parameters}) do
    %{type: "function", function: %{name: name, description: description, parameters: parameters}}
  end

  defp extract_system_message(messages) do
    case Enum.split_with(messages, fn m -> m[:role] == "system" || m[:role] == :system end) do
      {[], rest} -> {nil, rest}
      {system_msgs, rest} -> {Enum.map_join(system_msgs, "\n\n", & &1[:content]), rest}
    end
  end

  defp maybe_add_system(body, nil), do: body
  defp maybe_add_system(body, system), do: Map.put(body, :system, system)

  defp format_anthropic_messages(messages) do
    Enum.map(messages, &anthropic_message/1)
  end

  # Tool results from one assistant turn become a single user message of
  # tool_result blocks (Anthropic's required shape).
  defp anthropic_message(%{role: "tool_results", results: results}) do
    %{
      role: "user",
      content:
        Enum.map(results, fn result ->
          %{type: "tool_result", tool_use_id: result.id, content: result.content}
        end)
    }
  end

  defp anthropic_message(%{tool_calls: calls} = msg) when is_list(calls) and calls != [] do
    text_block =
      case msg[:content] do
        text when is_binary(text) and text != "" -> [%{type: "text", text: text}]
        _ -> []
      end

    tool_blocks =
      Enum.map(calls, fn call ->
        %{type: "tool_use", id: call.id, name: call.name, input: call.arguments}
      end)

    %{role: "assistant", content: text_block ++ tool_blocks}
  end

  defp anthropic_message(msg) do
    %{role: to_string(msg[:role]), content: to_string(msg[:content])}
  end

  defp format_openai_messages(messages) do
    Enum.flat_map(messages, &List.wrap(openai_message(&1)))
  end

  # Each tool result becomes its own `role: "tool"` message (OpenAI's shape).
  defp openai_message(%{role: "tool_results", results: results}) do
    Enum.map(results, fn result ->
      %{role: "tool", tool_call_id: result.id, name: result.name, content: result.content}
    end)
  end

  defp openai_message(%{tool_calls: calls} = msg) when is_list(calls) and calls != [] do
    %{
      role: "assistant",
      content: to_string(msg[:content]),
      tool_calls:
        Enum.map(calls, fn call ->
          %{
            id: call.id,
            type: "function",
            function: %{name: call.name, arguments: Jason.encode!(call.arguments)}
          }
        end)
    }
  end

  defp openai_message(msg) do
    %{role: to_string(msg[:role]), content: to_string(msg[:content])}
  end

  defp get_secret(key) do
    case Secret.get_by_service_and_key("llm", key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, nil} ->
        nil

      {:ok, secret} ->
        OpsCenter.Vault.decrypt!(secret.encrypted_value)

      _ ->
        nil
    end
  end
end

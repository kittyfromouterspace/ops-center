defmodule OpsCenterWeb.ErrorMessage do
  @moduledoc """
  Turns an error into a sentence a person can read (B-5399). Pages show
  `ErrorMessage.message(reason)` in a flash or next to a field, never
  `inspect(reason)`.

    * a string is shown as it is;
    * an Ash error gives one sentence per error, with the field name;
    * a known reason (`:not_found`, `:timeout`, …) has its own sentence;
    * another atom is put into words (`:vm_not_running` becomes "Vm not
      running.");
    * anything else gives a general sentence, and the detail goes to the
      server log, since it can hold internal names or values.

  The words are drafts for the owner's review like any user-facing text.
  """
  alias Ash.Error.Forbidden.Policy
  alias Ash.Error.Query.NotFound

  require Logger

  @general "Something went wrong. The details are in the server log."

  @known %{
    not_found: "Not found.",
    forbidden: "You are not allowed to do this.",
    unauthorized: "You are not allowed to do this.",
    timeout: "The request timed out. Try again.",
    nodedown: "The host agent is not reachable.",
    noconnection: "The host agent is not reachable.",
    econnrefused: "The service is not reachable.",
    not_configured: "This is not set up yet."
  }

  @doc "The sentence for `error`."
  @spec message(term()) :: String.t()
  def message(error)

  def message(text) when is_binary(text) do
    if String.printable?(text) and String.trim(text) != "", do: text, else: general(text)
  end

  def message({:error, reason}), do: message(reason)
  def message(%Ash.Error.Forbidden{}), do: @known.forbidden

  def message(%{errors: [_ | _] = errors} = error) when is_exception(error) do
    errors
    |> Enum.map(&one/1)
    |> Enum.uniq()
    |> case do
      [] -> general(error)
      sentences -> Enum.join(sentences, " ")
    end
  end

  def message(%NotFound{}), do: @known.not_found
  def message(%Policy{}), do: @known.forbidden

  def message(reason) when is_atom(reason) and not is_nil(reason) and not is_boolean(reason) do
    Map.get_lazy(@known, reason, fn -> sentence(humanise(reason)) end)
  end

  def message({:badrpc, reason}) when reason in [:nodedown, :timeout], do: message(reason)
  def message(other), do: general(other)

  @doc ~S'''
  The sentence for `error`, after what was being done:
  `message(:timeout, "Draining the server failed")` gives "Draining the
  server failed: the request timed out. Try again."
  '''
  @spec message(term(), String.t()) :: String.t()
  def message(error, doing) when is_binary(doing) do
    sentence = message(error)
    {first, rest} = String.split_at(sentence, 1)
    "#{doing}: #{String.downcase(first)}#{rest}"
  end

  @doc """
  Runs `fun` and returns its result; an exception becomes `{:error,
  exception}` instead of taking the page down. For event handlers that call
  code which raises on a missing record or an unreachable host.
  """
  @spec attempt((-> result)) :: result | {:error, Exception.t()} when result: term()
  def attempt(fun) when is_function(fun, 0) do
    fun.()
  rescue
    error -> {:error, error}
  end

  @doc "The messages for one field of an Ash error, for display next to that field."
  @spec field_errors(term(), atom()) :: [String.t()]
  def field_errors(%{errors: errors}, field) when is_list(errors) do
    for %{field: ^field} = error <- errors, text = text(error), do: text
  end

  def field_errors(_error, _field), do: []

  # One error inside an Ash error class.
  defp one(%NotFound{}), do: @known.not_found
  defp one(%Policy{}), do: @known.forbidden

  defp one(%{field: field} = error) when is_atom(field) and not is_nil(field) do
    case text(error) do
      nil -> general(error)
      text -> sentence("#{humanise(field)} #{text}")
    end
  end

  defp one(%{fields: [_ | _] = fields} = error) do
    case text(error) do
      nil -> general(error)
      text -> sentence("#{Enum.map_join(fields, ", ", &humanise/1)} #{text}")
    end
  end

  # An error Ash could not classify wraps something internal: no detail.
  defp one(%Ash.Error.Unknown.UnknownError{} = error), do: general(error)

  defp one(error) do
    case text(error) do
      nil -> general(error)
      text -> sentence(text)
    end
  end

  # The error's own message with its variables filled in ("must be less
  # than %{max}").
  defp text(%{message: message} = error) when is_binary(message) and message != "" do
    vars = error |> Map.get(:vars, []) |> List.wrap()

    Enum.reduce(vars, message, fn
      {key, value}, acc when is_binary(value) or is_number(value) or is_atom(value) ->
        String.replace(acc, "%{#{key}}", to_string(value))

      _other, acc ->
        acc
    end)
  end

  defp text(_error), do: nil

  defp humanise(value) do
    value |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  defp sentence(text) do
    text = String.trim(text)
    if String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> "."
  end

  defp general(detail) do
    Logger.warning("ErrorMessage: no readable message for #{inspect(detail, limit: 20, printable_limit: 500)}")

    @general
  end
end

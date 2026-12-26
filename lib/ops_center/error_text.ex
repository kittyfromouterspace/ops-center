defmodule OpsCenter.ErrorText do
  @moduledoc """
  One plain line from an error, for flashes, form messages and tool replies
  (B-5396).

  `Exception.message/1` on an Ash error class prints bread crumbs, the class
  name and, for a wrapped error, a stack trace. That is right for a log and
  wrong for a person. `plain/2` keeps only what the errors say:

    * a field error becomes "Field name message" (message variables filled
      in); `labels` maps a field to the word the page uses for it, or to
      `nil` to leave the field name out;
    * a string returned by a generic action comes back as that string;
    * a policy refusal becomes a fixed sentence (never the policy
      breakdown);
    * anything else becomes the first line of its message, or a fixed
      sentence. `inspect/1` output never appears.
  """

  @forbidden "You are not allowed to do that."
  @unknown "Something went wrong. Check the OpsCenter log."

  @spec plain(term(), %{optional(atom()) => String.t() | nil}) :: String.t()
  def plain(error, labels \\ %{})

  def plain(message, _labels) when is_binary(message), do: first_line(message)

  def plain(%Ash.Error.Forbidden{}, _labels), do: @forbidden

  def plain(%{errors: errors}, labels) when is_list(errors) and errors != [] do
    errors
    |> Enum.map(&plain(&1, labels))
    |> Enum.uniq()
    |> Enum.join("; ")
  end

  def plain(%Ash.Error.Unknown.UnknownError{error: message}, _labels) when is_binary(message), do: first_line(message)

  def plain(%{message: message} = error, labels) when is_binary(message) and message != "" do
    text = message |> fill(Map.get(error, :vars) || []) |> first_line()

    case field_label(Map.get(error, :field), labels) do
      nil -> text
      label -> "#{label} #{text}"
    end
  end

  def plain(error, _labels) when is_exception(error) do
    case error |> without_bread_crumbs() |> Exception.message() |> first_line() do
      "" -> @unknown
      line -> line
    end
  rescue
    _ -> @unknown
  end

  def plain(_other, _labels), do: @unknown

  # Ash prints an error's bread crumbs above its message.
  defp without_bread_crumbs(%{bread_crumbs: _} = error), do: %{error | bread_crumbs: []}
  defp without_bread_crumbs(error), do: error

  defp field_label(nil, _labels), do: nil

  defp field_label(field, labels) when is_atom(field) do
    case Map.fetch(labels, field) do
      {:ok, label} -> label
      :error -> field |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
    end
  end

  defp field_label(_field, _labels), do: nil

  defp fill(message, vars) do
    Enum.reduce(vars, message, fn
      {key, value}, acc when is_binary(value) or is_number(value) or is_atom(value) ->
        String.replace(acc, "%{#{key}}", to_string(value))

      _, acc ->
        acc
    end)
  end

  defp first_line(text) do
    text |> String.trim() |> String.split("\n", parts: 2) |> List.first() |> String.trim()
  end
end

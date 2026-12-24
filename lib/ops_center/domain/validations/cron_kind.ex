defmodule OpsCenter.Domain.Validations.CronKind do
  @moduledoc """
  B-44: what each cron kind needs.

  - `:http` needs a `path` and no `command`.
  - `:checkin` (B-42) has neither: the app runs the job and reports it.
  - `:command` needs a `command` (an argv list) and no `path`. The argv is
    never a shell string: 1 to 32 items, each 1 to 1024 bytes, no control
    characters and no single quote. The host agent checks the same rules
    again (`Fusebox.CronCommand.validate/1`) and does not trust these.
  """

  use Ash.Resource.Validation

  alias Ash.Changeset

  @max_args 32
  @max_arg_bytes 1024

  @doc "The argv rules, shared with `set_cron`. `:ok` or `{:error, message}`."
  @spec argv(term()) :: :ok | {:error, String.t()}
  def argv(argv) when is_list(argv) and argv != [] and length(argv) <= @max_args do
    if Enum.all?(argv, &arg?/1),
      do: :ok,
      else:
        {:error, "every command item must be 1 to #{@max_arg_bytes} bytes without control characters or single quotes"}
  end

  def argv(_), do: {:error, "command must be a list of 1 to #{@max_args} strings (argv, not a shell string)"}

  defp arg?(a) when is_binary(a),
    do:
      byte_size(a) in 1..@max_arg_bytes and String.valid?(a) and not String.contains?(a, "'") and
        not Regex.match?(~r/[\x00-\x1f\x7f]/u, a)

  defp arg?(_), do: false

  @impl true
  def validate(changeset, _opts, _context) do
    kind = Changeset.get_attribute(changeset, :kind)
    path = Changeset.get_attribute(changeset, :path)
    command = Changeset.get_attribute(changeset, :command)

    case kind do
      :checkin ->
        cond do
          not is_nil(path) ->
            {:error, field: :path, message: "a check-in cron has no path"}

          not is_nil(command) ->
            {:error, field: :command, message: "a check-in cron has no command"}

          true ->
            :ok
        end

      :command ->
        if is_nil(path) do
          with({:error, m} <- argv(command), do: {:error, field: :command, message: m})
        else
          {:error, field: :path, message: "a command cron has no path"}
        end

      _http ->
        cond do
          not is_binary(path) or path == "" ->
            {:error, field: :path, message: "an HTTP cron needs a path"}

          not is_nil(command) ->
            {:error, field: :command, message: "an HTTP cron has no command"}

          true ->
            :ok
        end
    end
  end
end

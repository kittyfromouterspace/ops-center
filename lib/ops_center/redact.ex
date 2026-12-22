defmodule OpsCenter.Redact do
  @moduledoc """
  Keeps secrets out of logs (B-5166).

  A crashed process prints its state, last message, exit reason and, in a
  supervisor report, its start arguments. Elixir's translator keeps that raw
  report next to its text, and log shipping used to `inspect` it. On
  2026-12-22 a crashed fusebox VM process shipped a project's secret bundle
  to the log store that way. The control plane holds more secrets than any
  host: decrypted env maps, sealed bundles, boot tokens, Cloak ciphers.

  `redact/1` walks any term and replaces with `"[REDACTED]"`:

    * the value of a sensitive key (`bundle_map`, `env_content`, `token`,
      `ciphers`, ...), atom or string;
    * the value of any string key that names a secret env var
      (`DB_PASSWORD`, `CLOAK_KEYS`, ...), the rule
      `OpsCenter.ControlPlane.BundleMigration` uses for sensitive bindings.

  `log_filter/2` is a `:logger` primary filter installed first at boot, so
  every event is redacted before Elixir's translator and any handler see it.

  A secret that is not under a key (a bare string argument in a stacktrace)
  is not detected: pass secrets in keyword options or named maps.
  """

  @redacted "[REDACTED]"

  @sensitive ~w(bundle_map bundle env_content boot_token token cookie password
                secret private_key ciphers)
  @sensitive_atoms Enum.map(@sensitive, &String.to_atom/1)

  @secret_env_name ~r/_KEY$|_KEYS$|_SECRET$|_PASSWORD$|_TOKEN$|_SIGNING_|CLOAK|PRIVATE_KEY/i

  @filter_id :ops_center_redact

  @doc "The term with the value of every sensitive key replaced."
  @spec redact(term()) :: term()
  def redact(list) when is_list(list), do: redact_list(list)

  def redact(%{__struct__: mod} = struct) when is_atom(mod) do
    struct
    |> Map.from_struct()
    |> redact_map()
    |> then(&Map.merge(struct, &1))
  end

  def redact(%{} = map), do: redact_map(map)

  def redact(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> redact_list() |> List.to_tuple()

  def redact(other), do: other

  # A `{key, value}` element is a keyword/proplist pair. Improper lists
  # (iodata tails) are walked as far as they go.
  defp redact_list([{key, value} | rest]) when is_atom(key) or is_binary(key),
    do: [{key, redact_value(key, value)} | redact_list(rest)]

  defp redact_list([head | rest]), do: [redact(head) | redact_list(rest)]
  defp redact_list([]), do: []
  defp redact_list(tail), do: redact(tail)

  defp redact_map(map), do: Map.new(map, fn {k, v} -> {k, redact_value(k, v)} end)

  defp redact_value(key, _value) when key in @sensitive_atoms, do: @redacted
  defp redact_value(key, _value) when key in @sensitive, do: @redacted

  defp redact_value(key, value) when is_binary(key) do
    if Regex.match?(@secret_env_name, key), do: @redacted, else: redact(value)
  end

  defp redact_value(_key, value), do: redact(value)

  @doc """
  `:logger` primary filter: redacts the event's report or format arguments.
  Never drops an event and never raises (a raising filter is removed by
  `:logger`).
  """
  @spec log_filter(:logger.log_event(), term()) :: :logger.log_event()
  def log_filter(%{msg: {:report, report}} = event, _extra) do
    %{event | msg: {:report, redact(report)}}
  rescue
    _ -> event
  end

  def log_filter(%{msg: {format, args}} = event, _extra) when is_list(args) do
    %{event | msg: {format, redact(args)}}
  rescue
    _ -> event
  end

  def log_filter(event, _extra), do: event

  @doc "Installs `log_filter/2` as the FIRST primary filter, ahead of Elixir's translator."
  @spec install() :: :ok
  def install do
    filter = {&__MODULE__.log_filter/2, []}
    %{filters: filters} = :logger.get_primary_config()
    rest = Keyword.delete(filters, @filter_id)
    :ok = :logger.set_primary_config(:filters, [{@filter_id, filter} | rest])
  end
end

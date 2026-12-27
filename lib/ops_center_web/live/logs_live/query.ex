defmodule OpsCenterWeb.LogsLive.Query do
  @moduledoc """
  Builds the LogsQL query for the Logs page.

  A fleet operator (`allowed = :all`) gets the query as typed, pipes
  included. For anyone else (B-5398) the query is
  `(their services) AND (what they asked for)`, and what they asked for must
  not be able to leave that group:

    * the service must be one of theirs, the host a plain name and the level
      one of the known levels;
    * the free search must have balanced brackets and quotes, no `|`
      outside quotes (a pipe runs after the filter and could widen it) and
      no backslash.

  With no services at all the answer is an error, never an unscoped query.
  """

  @levels ~w(all error warning info debug)
  @plain_name ~r/\A[A-Za-z0-9._-]+\z/

  @type filters :: %{level: String.t(), service: String.t(), host: String.t(), search: String.t()}

  @spec build(filters(), :all | [String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def build(filters, :all), do: {:ok, join(parts(filters))}

  def build(_filters, []), do: {:error, "You have no missions with logs."}

  def build(filters, services) when is_list(services) do
    with :ok <- check_level(filters.level),
         :ok <- check_service(filters.service, services),
         :ok <- check_host(filters.host),
         :ok <- check_search(filters.search) do
      scope = "(" <> Enum.map_join(services, " OR ", &service_clause/1) <> ")"

      case parts(filters) do
        [] -> {:ok, scope}
        parts -> {:ok, scope <> " AND (" <> join(parts) <> ")"}
      end
    end
  end

  # Match both JSON-ingested logs (service:) and syslog-ingested logs (app_name:).
  defp service_clause(service), do: "(service:#{service} OR app_name:#{service})"

  defp parts(filters) do
    []
    |> add(filters.level != "all", "level:#{filters.level}")
    |> add(filters.service != "all", service_clause(filters.service))
    |> add(filters.host != "all", "(host:#{filters.host} OR hostname:#{filters.host})")
    |> add(filters.search != "", filters.search)
  end

  defp add(parts, true, part), do: [part | parts]
  defp add(parts, false, _part), do: parts

  defp join([]), do: "*"
  defp join(parts), do: Enum.join(parts, " AND ")

  defp check_level(level) when level in @levels, do: :ok
  defp check_level(_level), do: {:error, "Unknown log level."}

  defp check_service("all", _services), do: :ok

  defp check_service(service, services) do
    if service in services, do: :ok, else: {:error, "You do not have access to that service."}
  end

  defp check_host("all"), do: :ok

  defp check_host(host) do
    if Regex.match?(@plain_name, host), do: :ok, else: {:error, "Unknown host."}
  end

  defp check_search(search), do: scan(String.graphemes(search), nil, 0)

  # Brackets and pipes only count outside quotes. Backslashes are refused
  # anywhere: escape rules are where a checker and LogsQL could disagree
  # about where a quote ends, and a scoped search does not need them.
  defp scan([], nil, 0), do: :ok
  defp scan([], nil, _depth), do: {:error, "The search has an unmatched bracket."}
  defp scan([], _quote, _depth), do: {:error, "The search has an unclosed quote."}

  defp scan(["\\" | _rest], _q, _depth), do: {:error, "Backslashes are only available to fleet operators."}

  defp scan([q | rest], q, depth), do: scan(rest, nil, depth)
  defp scan([_ | rest], q, depth) when not is_nil(q), do: scan(rest, q, depth)

  defp scan([c | rest], nil, depth) when c in ["\"", "'", "`"], do: scan(rest, c, depth)
  defp scan(["(" | rest], nil, depth), do: scan(rest, nil, depth + 1)
  defp scan([")" | _rest], nil, 0), do: {:error, "The search has an unmatched bracket."}
  defp scan([")" | rest], nil, depth), do: scan(rest, nil, depth - 1)

  defp scan(["|" | _rest], nil, _depth), do: {:error, "Pipes (|) are only available to fleet operators."}

  defp scan([_ | rest], nil, depth), do: scan(rest, nil, depth)
end

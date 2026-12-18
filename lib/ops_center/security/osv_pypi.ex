defmodule OpsCenter.Security.OsvPypi do
  @moduledoc """
  B-1478: OSV advisories for the pip stack under `/usr/local`.

  ## The layer that was invisible

  `HostPackageScan` inventories dpkg, so it never saw
  `/usr/local/lib/python3.X/dist-packages` — roughly fifteen distributions on
  several hosts which together ARE the Patroni process: the thing that controls
  Postgres failover and serves a REST API on :8008. patroni, urllib3, requests,
  certifi, psycopg2-binary, pysyncobj, psutil, py-consul.

  The irony that surfaced it (B-1482): the alert we DID raise was `python-pip`,
  the dpkg package, for a flaw in its *vendored* urllib3 — while the standalone
  urllib3 that Patroni actually imports sat one directory away, unscanned.

  ## PEP 503 normalisation is load-bearing, not cosmetic

  `Fusebox.HostPackages` reports names exactly as they appear on disk, because
  an inventory that disagrees with its own filesystem is a bad starting point.
  PyPI, however, indexes normalised names: lowercase with runs of `-_.`
  collapsed to a single `-`.

  Four of a compute host's sixteen distributions differ between the two forms:

      charset_normalizer  ->  charset-normalizer
      psycopg2_binary     ->  psycopg2-binary
      py_consul           ->  py-consul
      python_dateutil     ->  python-dateutil

  Querying the on-disk spelling returns `{"vulns": []}` for every one of them —
  not because they are clean, but because no such project exists on PyPI. A
  scanner that skipped this step would report a permanently clean quarter of the
  stack with total confidence. That is the same failure shape as B-1434's
  codename-versus-version key (B-1477), and it is why the transform lives here,
  next to the feed, rather than in the inventory.

  ## Fails closed

  Any transport, status or shape failure returns `{:error, reason}` rather than
  an empty list. `{:ok, []}` means OSV was asked and reported nothing;
  `{:error, _}` means we could not ask. The caller must hold existing findings
  on an error and never resolve them.
  """

  @osv_api "https://api.osv.dev/v1"
  @batch_size 1000
  @req_timeout 60_000

  @typedoc "One affected distribution and the advisories against it."
  @type hit :: %{
          name: String.t(),
          normalized_name: String.t(),
          version: String.t(),
          advisory_ids: [String.t()]
        }

  @doc """
  PEP 503 normalisation: lowercase, runs of `-`, `_` and `.` collapsed to `-`.

  Pure and public because this is the step whose absence produces a silent
  all-clear, so it is worth testing directly rather than only through a network
  call.
  """
  @spec normalize_name(String.t()) :: String.t()
  def normalize_name(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[-_.]+/, "-")
  end

  @doc """
  Advisories affecting `packages`, a list of `{name, version}` as installed.

  Returns `{:ok, [hit]}` — one entry per affected distribution, empty when none
  are — or `{:error, reason}`.
  """
  @spec advisories([{String.t(), String.t()}]) :: {:ok, [hit()]} | {:error, term()}
  def advisories([]), do: {:ok, []}

  def advisories(packages) when is_list(packages) do
    packages
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, acc} ->
      case query_batch(chunk) do
        {:ok, hits} -> {:cont, {:ok, acc ++ hits}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp query_batch(chunk) do
    queries =
      Enum.map(chunk, fn {name, version} ->
        %{package: %{name: normalize_name(name), ecosystem: "PyPI"}, version: version}
      end)

    case Req.post("#{@osv_api}/querybatch",
           json: %{queries: queries},
           receive_timeout: @req_timeout,
           retry: :transient,
           max_retries: 2
         ) do
      {:ok, %Req.Response{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, collect_hits(chunk, results)}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:osv_pypi_http, status}}

      {:error, reason} ->
        {:error, {:osv_pypi, reason}}
    end
  end

  @doc """
  Zip a chunk against OSV's positional results and keep only the affected.

  Pure and public: results come back positionally, and a zip that drifted by one
  would attribute one package's advisories to its neighbour — a wrong answer
  that still looks entirely plausible.
  """
  @spec collect_hits([{String.t(), String.t()}], [map()]) :: [hit()]
  def collect_hits(chunk, results) do
    chunk
    |> Enum.zip(results)
    |> Enum.flat_map(fn {{name, version}, result} ->
      case Map.get(result, "vulns") || [] do
        [] ->
          []

        vulns ->
          [
            %{
              name: name,
              normalized_name: normalize_name(name),
              version: version,
              advisory_ids: vulns |> Enum.map(&Map.get(&1, "id")) |> Enum.filter(&is_binary/1)
            }
          ]
      end
    end)
  end
end

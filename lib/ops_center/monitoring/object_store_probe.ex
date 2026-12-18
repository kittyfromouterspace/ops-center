defmodule OpsCenter.Monitoring.ObjectStoreProbe do
  @moduledoc """
  B-2524: an authenticated, read-only probe of every object-storage bucket a
  project is configured to use.

  From ~20:14Z on 2026-11-05 every authenticated GET against example_app's region-a
  bucket returned `504` after ~60 s. The region endpoints answered in
  milliseconds, the unauthenticated bucket root answered its 403 in 0.2 s, and
  the hosting provider's status page was green, so the only probe that would have seen it
  is an authenticated request against the bucket itself. Nothing in ops_center
  made one, and the exampleapp session found the outage in its own logs.

  ## What it does

  Each minute, for every bucket (`targets/0`):

    * `GET <bucket>/?list-type=2&max-keys=1` signed with SigV4, so it is a
      read-only ListObjectsV2. ops_center never writes into a project bucket
      (no canary object).
    * One `HealthCheck` row per bucket (`probe_id` `object-store:<project>:<bucket>`),
      upserted with the status, latency and a `consecutive_failures` counter in
      `metadata`. `ObjectStoreDegraded` reads those rows; the monitoring tick
      does no network I/O.

  It runs from ops_center, not inside the project VM, so a project outage
  cannot hide it.

  ## Where buckets come from

  Any env var named `OBJECT_STORE_BASE_URL` or `OBJECT_STORE_<X>_BASE_URL`,
  taken from `Project.config` or a secret binding. Credentials are
  `OBJECT_STORE_<X>_ACCESS_KEY` / `_SECRET_KEY`, falling back to the unprefixed
  `OBJECT_STORE_ACCESS_KEY` / `OBJECT_STORE_SECRET_KEY`. Only those bindings are
  decrypted. A URL that names no bucket (a bare region endpoint) is skipped.

  ## Classes

    * `:ok` — 2xx within `@slow_ms`.
    * `:slow` — 2xx, but slower than `@slow_ms`. Counts as a failure: during
      the incident's recovery reads took 5–15 s.
    * `:provider` — 5xx, a timeout or a transport error.
    * `:auth` — 4xx (bad credentials or policy). Ours to fix, not the
      provider's, and the rule reports it at lower severity.
  """

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ContainerSecretResolver
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.Project

  require Logger

  @probe_prefix "object-store:"
  @slow_ms 10_000
  @receive_timeout_ms 15_000
  @base_url ~r/^OBJECT_STORE(?:_([A-Z0-9]+))?_BASE_URL$/

  @type target :: %{
          project: String.t(),
          env_var: String.t(),
          url: String.t(),
          bucket: String.t(),
          region: String.t(),
          host: String.t(),
          access_key: String.t(),
          secret_key: String.t()
        }

  @doc "The `HealthCheck.probe_id` prefix every bucket row carries."
  def probe_prefix, do: @probe_prefix

  @doc "The latency above which a successful read still counts as a failure."
  def slow_ms, do: @slow_ms

  @doc "Probe every bucket and record the results. Returns the recorded samples."
  @spec run(keyword()) :: [map()]
  def run(opts \\ []), do: run_targets(targets(), opts)

  @doc "Probe the given targets and record the results (`run/1` without discovery)."
  @spec run_targets([target()], keyword()) :: [map()]
  def run_targets(targets, opts \\ []) do
    previous = previous_by_probe_id()

    targets
    |> Task.async_stream(&{&1, probe(&1, opts)},
      max_concurrency: 4,
      timeout: @receive_timeout_ms + 5_000,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, {target, result}} -> [record(target, result, Map.get(previous, probe_id(target)))]
      {:exit, _} -> []
    end)
  end

  @doc "Every bucket a project is configured to use, with its credentials."
  @spec targets() :: [target()]
  def targets do
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} -> Enum.flat_map(projects, &project_targets/1)
      _ -> []
    end
  rescue
    e ->
      Logger.warning("ObjectStoreProbe: target discovery failed: #{Exception.message(e)}")
      []
  end

  defp project_targets(project) do
    config = stringify(project.config || %{})

    names =
      Map.keys(config) ++
        Enum.map(
          ContainerBinding.list_for_project!(project.slug, authorize?: false),
          & &1.env_var_name
        )

    wanted = Enum.filter(Enum.uniq(names), &object_store_var?/1)

    if wanted == [] do
      []
    else
      secrets = ContainerSecretResolver.resolve_only(project.slug, wanted)
      env = Map.merge(Map.take(config, wanted), secrets)
      build_targets(project.slug, env)
    end
  rescue
    e ->
      Logger.warning("ObjectStoreProbe: #{project.slug}: #{Exception.message(e)}")
      []
  end

  defp object_store_var?(name), do: String.starts_with?(name, "OBJECT_STORE_")

  @doc """
  Targets from a project's resolved `OBJECT_STORE_*` env (pure). A bucket URL
  without credentials, or one that names no bucket, yields no target.
  """
  @spec build_targets(String.t(), %{optional(String.t()) => String.t()}) :: [target()]
  def build_targets(project, env) do
    env
    |> Enum.flat_map(fn {name, value} ->
      case Regex.run(@base_url, name) do
        nil -> []
        [_] -> [{name, nil, value}]
        [_, prefix] -> [{name, prefix, value}]
      end
    end)
    |> Enum.flat_map(fn {name, prefix, url} ->
      with {:ok, parsed} <- parse_url(url),
           {:ok, access, secret} <- credentials(env, prefix) do
        [
          Map.merge(parsed, %{
            project: project,
            env_var: name,
            access_key: access,
            secret_key: secret
          })
        ]
      else
        _ -> []
      end
    end)
    |> Enum.uniq_by(&{&1.host, &1.bucket})
    |> Enum.sort_by(& &1.env_var)
  end

  defp credentials(env, prefix) do
    pick = fn suffix ->
      (prefix && present(env["OBJECT_STORE_#{prefix}_#{suffix}"])) ||
        present(env["OBJECT_STORE_#{suffix}"])
    end

    case {pick.("ACCESS_KEY"), pick.("SECRET_KEY")} do
      {a, s} when is_binary(a) and is_binary(s) -> {:ok, a, s}
      _ -> :error
    end
  end

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil

  @doc """
  Split a bucket URL into its request URL, bucket and region (pure).

    * virtual-hosted: `https://<bucket>.<region>.objects.example.com`
    * path-style: `https://<region>.objects.example.com/<bucket>`

  A bare region endpoint names no bucket and is `:error`.
  """
  @spec parse_url(String.t()) :: {:ok, map()} | :error
  def parse_url(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) ->
        labels = String.split(host, ".")

        case path_bucket(uri.path) do
          nil when length(labels) >= 4 ->
            [bucket, region | _] = labels
            {:ok, %{url: "#{scheme}://#{host}/", bucket: bucket, region: region, host: host}}

          nil ->
            :error

          bucket ->
            {:ok,
             %{
               url: "#{scheme}://#{host}/#{bucket}/",
               bucket: bucket,
               region: hd(labels),
               host: host
             }}
        end

      _ ->
        :error
    end
  end

  def parse_url(_), do: :error

  defp path_bucket(nil), do: nil

  defp path_bucket(path) do
    case String.split(path, "/", trim: true) do
      [bucket | _] -> bucket
      [] -> nil
    end
  end

  @doc """
  One authenticated ListObjectsV2 against `target`. `opts[:plug]` stubs the
  transport in tests.
  """
  @spec probe(target(), keyword()) :: %{
          class: :ok | :slow | :provider | :auth,
          http_status: integer() | nil,
          latency_ms: non_neg_integer(),
          error: String.t() | nil
        }
  def probe(target, opts \\ []) do
    started = System.monotonic_time(:millisecond)

    req_opts =
      then(
        [
          url: target.url,
          params: ["list-type": 2, "max-keys": 1],
          aws_sigv4: [
            access_key_id: target.access_key,
            secret_access_key: target.secret_key,
            service: :s3,
            region: target.region
          ],
          receive_timeout: Keyword.get(opts, :receive_timeout, @receive_timeout_ms),
          connect_options: [timeout: 5_000],
          retry: false,
          decode_body: false
        ],
        &if(opts[:plug], do: Keyword.put(&1, :plug, opts[:plug]), else: &1)
      )

    result = Req.get(req_opts)
    latency = System.monotonic_time(:millisecond) - started
    classify(result, latency)
  rescue
    e -> %{class: :provider, http_status: nil, latency_ms: 0, error: Exception.message(e)}
  end

  @doc "Classify a Req result (pure)."
  def classify({:ok, %Req.Response{status: status}}, latency) when status in 200..299 do
    %{
      class: if(latency > @slow_ms, do: :slow, else: :ok),
      http_status: status,
      latency_ms: latency,
      error: nil
    }
  end

  def classify({:ok, %Req.Response{status: status}}, latency) when status in 400..499 do
    %{class: :auth, http_status: status, latency_ms: latency, error: "HTTP #{status}"}
  end

  def classify({:ok, %Req.Response{status: status}}, latency) do
    %{class: :provider, http_status: status, latency_ms: latency, error: "HTTP #{status}"}
  end

  def classify({:error, exception}, latency) do
    %{class: :provider, http_status: nil, latency_ms: latency, error: error_text(exception)}
  end

  defp error_text(%{reason: reason}), do: inspect(reason)
  defp error_text(e) when is_exception(e), do: Exception.message(e)
  defp error_text(other), do: inspect(other)

  @doc """
  The metadata for this sample given the previous row's (pure): carries the
  consecutive-failure counter, when the failure started and the last success.
  """
  @spec sample_metadata(target(), map(), map() | nil, DateTime.t()) :: map()
  def sample_metadata(target, result, previous_meta, now) do
    prev = previous_meta || %{}
    ok? = result.class == :ok
    stamp = DateTime.to_iso8601(now)

    %{
      "project" => target.project,
      "bucket" => target.bucket,
      "region" => target.region,
      "host" => target.host,
      "env_var" => target.env_var,
      "class" => to_string(result.class),
      "http_status" => result.http_status,
      "error" => result.error,
      "latency_ms" => result.latency_ms,
      "consecutive_failures" => if(ok?, do: 0, else: (prev["consecutive_failures"] || 0) + 1),
      "failing_since" => if(ok?, do: nil, else: prev["failing_since"] || stamp),
      "last_ok_at" => if(ok?, do: stamp, else: prev["last_ok_at"])
    }
  end

  defp record(target, result, previous) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    meta = sample_metadata(target, result, previous && previous.metadata, now)

    attrs = %{
      name: "object store #{target.project} #{target.bucket} (#{target.region})",
      check_type: :http,
      status: status(result.class),
      output: output(target, result),
      checked_at: now,
      response_time_ms: result.latency_ms,
      probe_id: probe_id(target),
      metadata: meta
    }

    case HealthCheck.upsert_probe_sample(attrs, authorize?: false) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.warning("ObjectStoreProbe: record #{probe_id(target)} failed: #{inspect(e)}")
    end

    meta
  end

  defp status(:ok), do: :passing
  defp status(:auth), do: :warning
  defp status(_), do: :critical

  defp output(target, %{class: :ok} = r), do: "#{target.bucket}: list ok in #{r.latency_ms} ms"

  defp output(target, r), do: "#{target.bucket}: #{r.class} (#{r.error || "HTTP #{r.http_status}"}) in #{r.latency_ms} ms"

  @doc false
  def probe_id(target), do: "#{@probe_prefix}#{target.project}:#{target.bucket}"

  defp previous_by_probe_id do
    require Ash.Query

    prefix = @probe_prefix

    HealthCheck
    |> Ash.Query.filter(contains(probe_id, ^prefix))
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} -> Map.new(rows, &{&1.probe_id, &1})
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end

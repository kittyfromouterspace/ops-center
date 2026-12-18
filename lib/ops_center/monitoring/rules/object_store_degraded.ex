defmodule OpsCenter.Monitoring.Rules.ObjectStoreDegraded do
  @moduledoc """
  B-2524: a project's object-storage bucket has failed its authenticated
  read-only probe three times in a row.

  On 2026-11-05 example_app's region-a bucket timed out every authenticated read
  (504 after ~60 s) for at least 15 hours, blocking every lakehouse read, and
  nothing alerted. The region endpoints and the unauthenticated bucket root
  answered fast throughout, so only an authenticated request against the
  bucket could see it. `OpsCenter.Jobs.ObjectStoreProbe` makes that request
  every minute; this rule reads the rows it writes and does no I/O itself.

  ## Firing

  One finding per (project, bucket) once `consecutive_failures >= 3`:

    * a 5xx, timeout, transport error or a read slower than 10 s →
      `:critical`. The bucket is on the project's serving or lakehouse path,
      and a slow bucket stalls it as surely as a dead one.
    * a 4xx (bad credentials or policy) → `:warning`. Ours to fix, not the
      provider's.

  The message names the bucket, region, HTTP status and latency, and whether
  the project's OTHER buckets are healthy. A provider fault in one region
  shows as "other buckets healthy"; our credentials breaking shows on all of
  them.

  ## Refusing to cry wolf

  A row older than `@stale_s` is skipped, not failed. It means the probe job
  stopped running, and that is not evidence about the bucket.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.ObjectStoreProbe

  @threshold 3
  @stale_s 600

  @impl true
  def remediation,
    do: %{
      owner: :gap,
      action: nil,
      note:
        "A provider fault cannot be fixed from here; the owed primitive is pausing the project's " <>
          "heavy object-store lanes (B-2524 runbook). A 4xx is a credential fix."
    }

  @impl true
  def runbook_path, do: "object-store-degraded.md"

  @impl true
  def route, do: :notify

  # Shadow for a week while the probe's latencies on the live buckets settle.
  @impl true
  def shadow_until, do: ~U[2026-11-14 00:00:00Z]

  @impl true
  def remediation_hint do
    "A project bucket is failing authenticated reads. Check whether it is the provider: " <>
      "are the project's other buckets healthy (see the message), does the region endpoint " <>
      "answer, and is there a the hosting provider status-page incident? If so, pause the project's heavy " <>
      "object-store lanes (for example_app: lakehouse rebuilds) and wait. A 4xx is ours: check " <>
      "the OBJECT_STORE_* bindings and the key's bucket policy."
  end

  @impl true
  def evaluate do
    case safe_read(HealthCheck) do
      {:ok, rows} -> findings(rows, DateTime.utc_now())
      _ -> []
    end
  end

  @doc "Pure: findings from the probe's HealthCheck rows."
  @spec findings([map()], DateTime.t()) :: [Finding.t()]
  def findings(rows, now) do
    probes =
      Enum.filter(rows, fn r ->
        is_binary(r.probe_id) and String.starts_with?(r.probe_id, ObjectStoreProbe.probe_prefix()) and
          fresh?(r, now)
      end)

    by_project = Enum.group_by(probes, &meta(&1, "project"))

    probes
    |> Enum.filter(&((meta(&1, "consecutive_failures") || 0) >= @threshold))
    |> Enum.map(fn r ->
      others =
        Enum.reject(Map.get(by_project, meta(r, "project"), []), &(&1.probe_id == r.probe_id))

      finding(r, others)
    end)
  end

  defp finding(row, others) do
    m = row.metadata || %{}
    project = m["project"]
    bucket = m["bucket"]
    region = m["region"]
    class = m["class"]

    what =
      case class do
        "slow" -> "slow reads (#{m["latency_ms"]} ms, over #{ObjectStoreProbe.slow_ms()} ms)"
        _ -> "#{m["error"] || "HTTP #{m["http_status"]}"} after #{m["latency_ms"]} ms"
      end

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{project}/#{bucket}",
      project: project,
      severity: if(class == "auth", do: :warning, else: :critical),
      message:
        "Object store bucket #{bucket} (#{region}) for #{project} failed #{m["consecutive_failures"]} " <>
          "authenticated reads in a row: #{what}. #{others_line(others)}",
      metadata: %{
        "project" => project,
        "bucket" => bucket,
        "region" => region,
        "host" => m["host"],
        "class" => class,
        "http_status" => m["http_status"],
        "latency_ms" => m["latency_ms"],
        "error" => m["error"],
        "consecutive_failures" => m["consecutive_failures"],
        "failing_since" => m["failing_since"],
        "last_ok_at" => m["last_ok_at"],
        "other_buckets" =>
          Enum.map(
            others,
            &%{
              "bucket" => meta(&1, "bucket"),
              "region" => meta(&1, "region"),
              "class" => meta(&1, "class")
            }
          )
      }
    }
  end

  defp others_line([]), do: "No other bucket is configured for this project."

  defp others_line(others) do
    {ok, bad} = Enum.split_with(others, &(meta(&1, "class") == "ok"))
    label = fn r -> "#{meta(r, "bucket")} (#{meta(r, "region")})" end

    cond do
      bad == [] ->
        "The project's other buckets are healthy: #{Enum.map_join(ok, ", ", label)}."

      ok == [] ->
        "The project's other buckets are failing too: #{Enum.map_join(bad, ", ", label)}."

      true ->
        "Other buckets: healthy #{Enum.map_join(ok, ", ", label)}; failing #{Enum.map_join(bad, ", ", label)}."
    end
  end

  defp fresh?(%{checked_at: %DateTime{} = t}, now), do: DateTime.diff(now, t, :second) <= @stale_s
  defp fresh?(_, _), do: false

  defp meta(row, key), do: Map.get(row.metadata || %{}, key)
end

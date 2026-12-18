defmodule OpsCenter.Monitoring.Rules.MeilisearchIndexingStalled do
  @moduledoc """
  Meilisearch is holding a batch in `processing` with **no forward progress**.

  ## B-783 → B-3418: from queue depth to age to progress

  On 2026-07-29 `meilisearch_task_backlog` fired on a compute host, a compute host and
  a build host within 25 minutes of each other. It measured queue DEPTH, which was
  equally true of two organic ingests (finishing 50k-doc batches in 140-240 s)
  and one deadlock (byte-identical counters for ~55 min, ~0.4% CPU, 24 threads
  parked in `futex_do_wait`). This rule separated them by the age of the
  oldest in-flight batch, statelessly.

  That worked until 2026-12-04, when the first full CN Gold projection put a
  60.45M-document batch (uid `700233`, 3,024 tasks) on all three hosts at once.
  It was advancing at 560-750k docs/min on 7-8 cores — the opposite of a wedge —
  but its age crossed the 15/30 min thresholds and the rule went critical. The
  ops agent read that as a wedge and proposed a `stop_start` of
  `meilisearch.service`, which would have thrown away an hour of indexing and
  restarted from zero.

  Age is a proxy for progress. Read the real thing: Meili 1.x exposes
  `progress.steps[*].finished/total` and `progress.percentage` for the batch
  currently `processing`. A stall is the SAME batch uid with an IDENTICAL
  progress fingerprint across two observations (> 15 min warning, > 30 min
  critical), held in `OpsCenter.Monitoring.ProgressObservation`. Age is kept
  only as a fallback when progress counters are absent, and is capped at
  warning — a big batch with no counters must not be called a critical wedge.

  The message carries the observed percentage, rate and ETA so a reader can
  tell busy from stuck at a glance.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.ProgressObservation

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :restart_managed_unit,
      note:
        "Declared meilisearch.service is restartable with restart_mode :stop_start (B-3220), " <>
          "but ONLY after progress is confirmed frozen — a progressing batch must never be restarted (B-3418)."
    }

  @container_port 7701
  @stall_seconds 15 * 60
  @critical_seconds 30 * 60

  @impl true
  def runbook_path, do: "meilisearch.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Confirm the batch's progress counters are FROZEN (same uid, same finished/total across " <>
      "two observations > 15m apart) before ANY stop/start — a large batch can be old and " <>
      "perfectly healthy (B-3418). If progress is advancing, leave it alone; the rate and ETA " <>
      "in the alert show it is working. Only a frozen batch warrants `systemctl stop` then " <>
      "`start`: a plain `restart` re-acquires the same batch and wedges again, and cancellation " <>
      "posted while wedged just queues behind it. Verify recovery by watching progress ADVANCE, " <>
      "not by `health: available` — a wedged instance reports healthy and serves stale results. " <>
      "Runbook: meilisearch.md."
  end

  @impl true
  def evaluate do
    master_key = Application.get_env(:ops_center, :meilisearch_master_key)

    if is_nil(master_key) or master_key == "" do
      []
    else
      headers = [{"authorization", "Bearer #{master_key}"}]

      Enum.flat_map(FirecrackerManager.configured_servers(), fn server ->
        case processing_state(server, headers) do
          :idle ->
            ProgressObservation.clear(server)
            []

          # A transient read failure must not reset a freeze that is real, nor
          # fire on information we do not have.
          :unknown ->
            []

          {:ok, observation} ->
            previous = ProgressObservation.observe(server, observation, observation.observed_at)

            case decision(previous, observation) do
              nil -> []
              finding -> [finding]
            end
        end
      end)
    end
  rescue
    e ->
      Logger.warning("MeilisearchIndexingStalled.evaluate failed: #{Exception.message(e)}")
      []
  end

  @doc """
  Pure core: classify one observation against the previous one.

  Returns a `Finding` when the batch is stalled, `nil` when it is advancing or
  too young. With progress counters, the threshold is 15 min (warning) / 30
  min (critical). With no counters, the age fallback is capped at warning: a
  large batch cannot be declared a critical wedge on age alone.
  """
  @spec decision(map() | nil, map()) :: Finding.t() | nil
  def decision(nil, _observation), do: nil

  def decision(previous, observation) do
    uid = Map.get(observation, :batch_uid)
    fingerprint = Map.get(observation, :fingerprint)

    cond do
      # Progress is unavailable (older Meili / a step without counters): fall
      # back to batch age, but never call it critical — see the moduledoc.
      is_nil(fingerprint) ->
        age_fallback(observation)

      not is_nil(uid) and Map.get(previous, :batch_uid) == uid and
        not is_nil(Map.get(previous, :fingerprint)) and
          Map.get(previous, :fingerprint) == fingerprint ->
        frozen_s = observation.observed_at - previous.observed_at

        severity =
          cond do
            frozen_s > @critical_seconds -> :critical
            frozen_s > @stall_seconds -> :warning
            true -> nil
          end

        if severity, do: finding(observation, severity, frozen_s, :progress)

      # Counters moved, or a different batch is in flight: no stall regardless
      # of the batch's age (the 2026-12-04 60M-doc case).
      true ->
        nil
    end
  end

  defp age_fallback(observation) do
    age_s = Map.get(observation, :age_s)

    if is_number(age_s) and age_s > @stall_seconds do
      finding(observation, :warning, age_s, :age)
    end
  end

  defp finding(observation, severity, seconds, detection) do
    uid = Map.get(observation, :batch_uid)
    percentage = Map.get(observation, :percentage)
    finished = Map.get(observation, :finished)
    total = Map.get(observation, :total)
    rate = Map.get(observation, :last_rate)

    position =
      cond do
        is_number(percentage) ->
          "#{Float.round(percentage, 1)}%"

        is_number(finished) and is_number(total) and total > 0 ->
          "#{format_count(finished)}/#{format_count(total)} docs"

        true ->
          "progress counters unavailable"
      end

    pace =
      if is_number(rate) and rate > 0 do
        docs_per_min = round(rate * 60)

        eta =
          if is_number(total) and is_number(finished) and total > finished do
            " (~#{div(round((total - finished) / rate), 60)} min left at that rate)"
          else
            ""
          end

        "Last observed rate ~#{format_count(docs_per_min)} docs/min#{eta}"
      else
        "No rate sample in this streak"
      end

    headline =
      if detection == :progress do
        "Meilisearch has held batch #{inspect(uid)} at #{position} with NO forward progress " <>
          "for #{div(seconds, 60)}m"
      else
        "Meilisearch has held a batch in `processing` for #{div(seconds, 60)}m " <>
          "(#{position}; no progress counters to confirm a freeze)"
      end

    %Finding{
      rule_module: __MODULE__,
      scope_key: Map.fetch!(observation, :server),
      severity: severity,
      message:
        headline <>
          ". " <>
          pace <>
          ". " <>
          "A large batch can be old and healthy — confirm frozen progress before any stop/start (B-3418).",
      metadata: %{
        "server" => Map.fetch!(observation, :server),
        "detection" => to_string(detection),
        "batch_uid" => uid,
        "progress_percentage" => percentage,
        "documents_finished" => finished,
        "documents_total" => total,
        "last_observed_docs_per_min" => if(is_number(rate), do: round(rate * 60)),
        "stalled_for_seconds" => seconds,
        "stall_threshold_seconds" => @stall_seconds,
        "critical_threshold_seconds" => @critical_seconds
      }
    }
  end

  defp format_count(n) when n >= 1_000_000, do: "#{trim(Float.round(n / 1_000_000, 1))}M"
  defp format_count(n) when n >= 1_000, do: "#{trim(Float.round(n / 1_000, 1))}k"
  defp format_count(n), do: Integer.to_string(n)

  defp trim(value) when is_float(value) and value == trunc(value), do: Integer.to_string(trunc(value))

  defp trim(value), do: Float.to_string(value)

  # --- observation -----------------------------------------------------------

  @doc """
  Parse one Meili `/batches` result into the cross-tick observation shape.

  `fingerprint` is `nil` when the batch has no usable progress counters; that
  is what sends `decision/2` down the age-fallback path.
  """
  @spec observation_from_batch(map(), integer()) :: map()
  def observation_from_batch(batch, now_s) when is_map(batch) do
    progress = Map.get(batch, "progress") || %{}
    details = Map.get(batch, "details") || %{}
    uid = Map.get(batch, "uid")
    received = Map.get(details, "receivedDocuments")
    {finished, total} = progress_counts(progress, received)

    %{
      server: Map.get(batch, "server"),
      batch_uid: if(is_integer(uid), do: uid),
      fingerprint: fingerprint(progress),
      percentage: percentage(progress, finished, total),
      finished: finished,
      total: total,
      age_s: started_at_age(Map.get(batch, "startedAt"), now_s),
      observed_at: now_s,
      last_rate: nil
    }
  end

  @doc "A progress fingerprint: the counters that must stay byte-identical to mean a stall."
  @spec fingerprint(map()) :: term() | nil
  def fingerprint(%{"steps" => steps}) when is_list(steps) do
    parts =
      steps
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn step ->
        {Map.get(step, "current"), Map.get(step, "finished"), Map.get(step, "total")}
      end)

    if parts == [], do: nil, else: {:steps, parts}
  end

  def fingerprint(%{"percentage" => percentage}) when is_number(percentage), do: {:percentage, percentage}

  def fingerprint(_), do: nil

  defp progress_counts(%{"steps" => steps}, received) when is_list(steps) do
    step =
      steps
      |> Enum.filter(&is_map/1)
      |> Enum.max_by(fn s -> Map.get(s, "total") || 0 end, fn -> nil end)

    case step do
      %{"finished" => finished, "total" => total}
      when is_number(finished) and is_number(total) ->
        {trunc(finished), trunc(total)}

      _ ->
        from_percentage(steps, received)
    end
  end

  defp progress_counts(_progress, received), do: from_percentage([], received)

  defp from_percentage(_steps, received) when is_number(received) and received > 0, do: {nil, trunc(received)}

  defp from_percentage(_, _), do: {nil, nil}

  defp percentage(progress, finished, total) do
    case Map.get(progress, "percentage") do
      p when is_number(p) ->
        p

      _ ->
        if is_number(finished) and is_number(total) and total > 0 do
          finished / total * 100
        end
    end
  end

  defp started_at_age(timestamp, now_s) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, dt, _} -> max(DateTime.diff(DateTime.from_unix!(now_s, :second), dt, :second), 0)
      _ -> nil
    end
  end

  defp started_at_age(_, _), do: nil

  # --- HTTP ------------------------------------------------------------------

  # Read the in-flight batch with its progress. Meili 1.x returns progress on
  # `/batches`; older versions (or a step with no counters) fall back to the
  # `/tasks` age path, which `decision/2` caps at warning.
  defp processing_state(server, headers) do
    ip = FirecrackerManager.fc_bridge_ip(server)
    base = "http://#{ip}:#{@container_port}"
    opts = [headers: headers, receive_timeout: 10_000, connect_options: [timeout: 5_000]]
    now_s = System.system_time(:second)

    case Req.get("#{base}/batches?statuses=processing&limit=1", opts) do
      {:ok, %{status: 200, body: %{"results" => []}}} ->
        :idle

      {:ok, %{status: 200, body: %{"results" => [batch | _]}}} when is_map(batch) ->
        {:ok, observation_from_batch(Map.put(batch, "server", server), now_s)}

      other ->
        Logger.debug(
          "MeilisearchIndexingStalled: /batches unavailable on #{server} (#{inspect(other)}) — using /tasks age fallback"
        )

        tasks_state(server, base, opts, now_s)
    end
  end

  defp tasks_state(server, base, opts, now_s) do
    case Req.get("#{base}/tasks?statuses=processing&limit=20", opts) do
      {:ok, %{status: 200, body: %{"results" => []}}} ->
        :idle

      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        case age_from(results, DateTime.from_unix!(now_s, :second)) do
          :unknown ->
            :unknown

          {:ok, age_s} ->
            {:ok,
             %{
               server: server,
               batch_uid: nil,
               fingerprint: nil,
               percentage: nil,
               finished: nil,
               total: nil,
               age_s: age_s,
               observed_at: now_s,
               last_rate: nil
             }}
        end

      {:ok, %{status: status, body: body}} ->
        Logger.warning("MeilisearchIndexingStalled: unexpected #{status} from #{server}: #{inspect(body)}")

        :unknown

      {:error, reason} ->
        Logger.warning("MeilisearchIndexingStalled: request failed on #{server}: #{inspect(reason)}")

        :unknown
    end
  end

  @doc false
  @spec age_from([map()], DateTime.t()) :: {:ok, non_neg_integer()} | :idle | :unknown
  def age_from(results, now \\ DateTime.utc_now()) do
    results
    |> Enum.map(&Map.get(&1, "startedAt"))
    |> Enum.flat_map(fn
      ts when is_binary(ts) ->
        case DateTime.from_iso8601(ts) do
          {:ok, dt, _} -> [DateTime.diff(now, dt, :second)]
          _ -> []
        end

      _ ->
        []
    end)
    |> case do
      [] -> :unknown
      ages -> {:ok, max(Enum.max(ages), 0)}
    end
  end
end

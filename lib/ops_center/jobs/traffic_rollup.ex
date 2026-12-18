defmodule OpsCenter.Jobs.TrafficRollup do
  @moduledoc """
  B-3239: every 5 minutes, (re)write the last two closed 5-minute traffic
  buckets from the HAProxy access log (see `OpsCenter.Traffic`).

  Re-collecting the older bucket picks up log lines that arrived late; a
  bucket is replaced, never added to, so the second pass cannot double count.
  `unique` keeps the two ops_center nodes from running one pass twice.
  """

  use Oban.Worker, queue: :default, max_attempts: 2, unique: [period: 240]

  alias OpsCenter.Traffic

  require Logger

  @impl Oban.Worker
  # No leadership check here: Oban's Cron plugin inserts the job once (on the
  # leader) and `unique` keeps a second insert out, but ANY node may execute
  # it. A `leader?()` gate at execution time silently dropped every pass that
  # landed on the follower: 2026-11-29 the rollup stopped at 23:35 while the
  # follower kept picking the jobs up.
  def perform(%Oban.Job{args: args}), do: run(args)

  defp run(args) do
    now = args |> Map.get("now") |> parse_now()

    results =
      for bucket <- Traffic.due_buckets(now) do
        case Traffic.rollup_bucket(bucket) do
          {:ok, summary} ->
            summary

          {:error, reason} ->
            Logger.warning("TrafficRollup: bucket #{DateTime.to_iso8601(bucket)} failed: #{inspect(reason)}")

            {:error, reason}
        end
      end

    Traffic.broadcast_updated(List.last(Traffic.due_buckets(now)))

    case Enum.filter(results, &match?({:error, _}, &1)) do
      [] -> :ok
      [{:error, reason} | _] -> {:error, reason}
    end
  end

  defp parse_now(nil), do: DateTime.utc_now()

  defp parse_now(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> t
      _ -> DateTime.utc_now()
    end
  end
end

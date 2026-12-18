defmodule OpsCenter.Jobs.SituationDigest do
  @moduledoc """
  B-2621 switch: the daily digest for P3/P4 situations.

  When situation notifications are authoritative
  (`config :ops_center, :situation_notifications, :authoritative`), P3/P4
  situations don't interrupt: `Insight.SituationNotifier` records a
  `:digest` line per situation per UTC day and leaves it undelivered, and
  THIS job sends ONE Discord message per day listing the day's lines, then
  stamps them (`delivered_at`). Nothing here is shadow: it delivers only
  rows recorded with `mode: :live`, so a shadow week's backlog is untouched
  and flipping back to `:shadow` stops it from sending anything new.

  Daily at 06:15 UTC. If there are no undelivered live digest lines, it
  sends nothing (a quiet day is no message).
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.Insight.SituationNotification

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(_job) do
    {_sent, count} = run()
    if count > 0, do: Logger.info("SituationDigest: sent one digest with #{count} line(s)")
    :ok
  end

  @doc """
  Deliver every undelivered live digest line in ONE message. Returns
  `{sent?, line_count}` — `sent?` is false when there was nothing to send
  or no webhook configured (the rows stay undelivered so the next run
  retries).
  """
  @spec run() :: {boolean(), non_neg_integer()}
  def run(now \\ DateTime.utc_now()) do
    rows =
      SituationNotification
      |> Ash.Query.filter(kind == :digest)
      |> Ash.Query.filter(mode == :live)
      |> Ash.Query.filter(is_nil(delivered_at))
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.read!(authorize?: false)

    case rows do
      [] ->
        {false, 0}

      rows ->
        body = Enum.map_join(rows, "\n", fn r -> "• #{r.band} #{r.title || r.situation_key}" end)
        title = "Situation digest — #{length(rows)} P3/P4 situation(s), #{DateTime.to_date(now)}"

        case DiscordNotifier.notify_situation_digest(title, body) do
          :ok ->
            Enum.each(rows, &Ash.update!(&1, %{}, action: :mark_delivered, authorize?: false))
            {true, length(rows)}

          :skip ->
            {false, length(rows)}
        end
    end
  rescue
    e ->
      Logger.warning("SituationDigest failed: #{Exception.message(e)}")
      {false, 0}
  end
end

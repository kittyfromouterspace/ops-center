defmodule OpsCenter.Jobs.SuppressionExpiryWarner do
  @moduledoc """
  B-020: Notify operators when alert suppressions are about to expire.

  Runs every minute (Oban Cron). Queries `AlertSuppression` rows where
  `suppressed_until` is 9–11 minutes away and `expiry_notified_at` IS
  NULL, then sends a notify-tier Discord message to the per-project (or
  default) webhook.

  Idempotent: missed minutes are harmless; the 2-minute query window
  absorbs single-tick skips. Once notified, `expiry_notified_at` is set
  so the same suppression is never re-notified.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.Domain.AlertSuppression
  alias OpsCenter.Domain.Project

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.utc_now()

    case fetch_expiring_suppressions(now) do
      {:ok, suppressions} ->
        Enum.each(suppressions, &notify_and_mark/1)
        :ok

      {:error, reason} ->
        Logger.warning("SuppressionExpiryWarner: query failed: #{inspect(reason)}")
        :ok
    end
  end

  defp fetch_expiring_suppressions(now) do
    # Window: between 9 and 11 minutes until expiry
    window_start = DateTime.shift(now, minute: 9)
    window_end = DateTime.shift(now, minute: 11)

    AlertSuppression
    |> Ash.Query.filter(
      suppressed_until >= ^window_start and
        suppressed_until <= ^window_end and
        is_nil(expiry_notified_at)
    )
    |> Ash.read(authorize?: false)
  end

  defp notify_and_mark(suppression) do
    scope_key = suppression.scope_key

    webhook_url = resolve_webhook(scope_key)

    if webhook_url do
      DiscordNotifier.send_suppression_expiry(webhook_url, suppression)
    end

    mark_notified(suppression)
  end

  defp resolve_webhook(nil) do
    DiscordNotifier.default_webhook_url()
  end

  defp resolve_webhook(scope_key) do
    case Ash.read(Project,
           action: :by_slug,
           arguments: %{slug: scope_key},
           authorize?: false
         ) do
      {:ok, [project]} ->
        OpsCenter.Agent.ProjectWebhook.url(project) || DiscordNotifier.default_webhook_url()

      _ ->
        DiscordNotifier.default_webhook_url()
    end
  end

  defp mark_notified(suppression) do
    suppression
    |> Ash.Changeset.for_update(:update, %{expiry_notified_at: DateTime.utc_now()}, authorize?: false)
    |> Ash.update!(authorize?: false)
  rescue
    e ->
      Logger.warning("SuppressionExpiryWarner: failed to mark notified for #{suppression.id}: #{Exception.message(e)}")
  end
end

defmodule OpsCenter.Notifications.AlertMailer do
  @moduledoc """
  Sends email notifications for monitoring alerts and recoveries.
  Records each notification as an AlertNotification for audit trail.
  """

  import Swoosh.Email

  alias OpsCenter.Domain.AlertNotification
  alias OpsCenter.Mailer

  require Logger

  # B-4729 scrub: from-address is per-install config (OpsCenter.Site).
  defp alerts_from, do: {"OpsCenter Alerts", elem(OpsCenter.Site.mailer_from(), 1)}

  def send_alert(alert, recipient) do
    severity = alert.severity |> to_string() |> String.upcase()
    duration = format_duration(alert.first_failed_at)

    email =
      new()
      |> from(alerts_from())
      |> to(recipient)
      |> subject("[#{severity}] #{alert.service_name} — #{format_type(alert.alert_type)}")
      |> text_body("""
      SERVICE ALERT

      Service:    #{alert.service_name}
      Type:       #{format_type(alert.alert_type)}
      Severity:   #{severity}
      Failures:   #{alert.consecutive_failures} consecutive
      Since:      #{format_time(alert.first_failed_at)} (#{duration} ago)
      Message:    #{alert.message || "N/A"}

      --
      OpsCenter Monitoring
      #{OpsCenter.Site.public_url()}/monitoring
      """)

    case Mailer.deliver(email) do
      {:ok, _} ->
        record_notification(alert, recipient, :alert_fired)
        Logger.info("Alert email sent for #{alert.service_name} to #{recipient}")
        :ok

      {:error, reason} ->
        Logger.error("Failed to send alert email for #{alert.service_name}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  def send_recovery(alert, recipient) do
    duration = format_duration(alert.first_failed_at, alert.resolved_at || DateTime.utc_now())

    email =
      new()
      |> from(alerts_from())
      |> to(recipient)
      |> subject("[RESOLVED] #{alert.service_name} recovered")
      |> text_body("""
      SERVICE RECOVERED

      Service:    #{alert.service_name}
      Type:       #{format_type(alert.alert_type)}
      Resolved:   #{format_time(DateTime.utc_now())}
      Duration:   #{duration}
      Failures:   #{alert.consecutive_failures} before recovery

      --
      OpsCenter Monitoring
      #{OpsCenter.Site.public_url()}/monitoring
      """)

    case Mailer.deliver(email) do
      {:ok, _} ->
        record_notification(alert, recipient, :alert_resolved)
        Logger.info("Recovery email sent for #{alert.service_name} to #{recipient}")
        :ok

      {:error, reason} ->
        Logger.error("Failed to send recovery email for #{alert.service_name}: #{inspect(reason)}")

        {:error, reason}
    end
  end

  defp record_notification(alert, recipient, type) do
    AlertNotification.create!(
      %{
        alert_id: alert.id,
        channel: :email,
        recipient: recipient,
        sent_at: DateTime.utc_now(),
        notification_type: type
      },
      authorize?: false
    )
  rescue
    e ->
      Logger.error("Failed to record alert notification: #{inspect(e)}")
  end

  defp format_type(type) do
    type
    |> to_string()
    |> String.replace("_", " ")
  end

  defp format_duration(nil), do: "unknown"

  defp format_duration(since) do
    format_duration(since, DateTime.utc_now())
  end

  defp format_duration(nil, _to), do: "unknown"

  defp format_duration(from, to) do
    diff = DateTime.diff(to, from, :second)

    cond do
      diff < 60 -> "#{diff}s"
      diff < 3600 -> "#{div(diff, 60)}m"
      true -> "#{div(diff, 3600)}h #{div(rem(diff, 3600), 60)}m"
    end
  end

  defp format_time(nil), do: "N/A"
  defp format_time(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
end

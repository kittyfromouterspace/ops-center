defmodule OpsCenter.Agent.MobilePush do
  @moduledoc """
  B-160: push dispatcher, running *beside* the Discord notifier at the
  monitoring hooks (`monitoring.ex` `do_notify/1` and the recovery call).
  A parallel channel, not a rewrite: the alert engine is untouched, and a
  push failure must never break the Discord path or the dispatch loop —
  every entry point down here is best-effort and rescue-all.

  WHO is pushed is `OpsCenter.Notifications.Audience` (B-2317): admins plus
  members of the alert's projects, through their notification preferences.
  Weights follow the existing tiering (`DiscordNotifier.alert_tier/1`,
  playbook M1 / §M6):

  | tier        | push                                  |
  |-------------|---------------------------------------|
  | `:page`     | high priority, interruptive           |
  | `:notify`   | normal priority                       |
  | `:dashboard`| **no push at all** — phone stays quiet |

  Delivery goes to the Expo Push API (`https://exp.host/--/api/v2/push/send`),
  batched to 100 messages per request. Expo answers per message in submission
  order, so a `DeviceNotRegistered` error names its token — which is then
  soft-revoked here, so a stale install self-prunes instead of erroring on
  every tick.

  An optional Expo access token (`EXPO_PUSH_ACCESS_TOKEN`, see runtime.exs)
  authenticates the send endpoint — unauthenticated sends work but are
  shared-rate-limited. Tests stub the HTTP layer by setting
  `:mobile_push_test_plug` (a `Req.Test` plug) in application config.
  """

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.Domain.PushDevice
  alias OpsCenter.Notifications.Audience

  require Ash.Query
  require Logger

  @config_domain :ops_center
  @config_key :push_devices_http_opts

  @doc "Push a fresh alert to registered devices. Never raises."
  def notify_alert(alert) do
    case DiscordNotifier.alert_tier(alert) do
      :dashboard ->
        :ok

      tier ->
        title = "#{alert.service_name} — #{alert.alert_type}"
        push_devices(tier, title, truncate(alert.message), "alert", alert)
    end
  end

  @doc """
  B-2621 switch: push a SITUATION page or notify to ADMIN devices.

  The situation queue ranks and owns, so the ping is about the situation, not
  one alert: `:page` is high priority (interruptive), `:notify` normal. Never
  raises.
  """
  def notify_situation(kind, title, body) when kind in [:page, :notify] do
    devices =
      PushDevice
      |> Ash.Query.filter(is_nil(revoked_at))
      |> Ash.Query.filter(exists(user, platform_role == :admin))
      |> Ash.read!(authorize?: false)

    if devices == [] do
      :ok
    else
      priority = if kind == :page, do: "high", else: "normal"
      data = %{"kind" => "situation", "band" => to_string(kind)}

      payloads =
        Enum.map(devices, fn device ->
          payload_for(device, title, body, priority, data)
        end)

      deliver(devices, payloads)
      :ok
    end
  rescue
    exception ->
      Logger.warning("MobilePush: notify_situation raised: #{Exception.format(:error, exception, __STACKTRACE__)}")

      :ok
  end

  @doc """
  Push an approval-needed ping to ADMIN devices only (B-2291): approvals are
  an admin surface, so a member's registered phone never buzzes for one.
  High priority — usually an agent is blocked mid-run. Never raises.
  """
  def notify_approval(title, body, extra_data \\ %{}) do
    devices =
      PushDevice
      |> Ash.Query.filter(is_nil(revoked_at))
      |> Ash.Query.filter(exists(user, platform_role == :admin))
      |> Ash.read!(authorize?: false)

    if devices == [] do
      :ok
    else
      data = Map.merge(%{"kind" => "approval"}, extra_data)

      payloads =
        Enum.map(devices, fn device ->
          payload_for(device, title, body, "high", data)
        end)

      deliver(devices, payloads)
      :ok
    end
  rescue
    exception ->
      Logger.warning("MobilePush: notify_approval raised: #{Exception.format(:error, exception, __STACKTRACE__)}")

      :ok
  end

  @doc "Push a quiet recovery notification. Never raises."
  def notify_recovery(alert) do
    case DiscordNotifier.alert_tier(alert) do
      # Recovery follows its alert's tier: a :page outage getting resolved
      # still deserves a push, formatted quietly (M11).
      :dashboard ->
        :ok

      tier ->
        title = "Resolved: #{alert.service_name}"
        push_devices(tier, title, recovery_body(alert), "recovery", alert)
    end
  end

  defp push_devices(tier, title, body, kind, alert) do
    devices = alert |> Audience.user_ids_for(tier) |> active_devices()

    if devices == [] do
      :ok
    else
      data = %{
        "kind" => kind,
        "alert_id" => alert.id,
        "alert_type" => to_string(alert.alert_type),
        "service_name" => alert.service_name,
        "tier" => to_string(tier)
      }

      payloads =
        Enum.map(devices, fn device ->
          payload_for(device, title, body, priority(tier, kind), data)
        end)

      deliver(devices, payloads)
      :ok
    end
  end

  # B-2317: only the devices of the people the alert is FOR (admins + members
  # of the affected projects, through their preferences) — not every phone.
  defp active_devices([]), do: []

  defp active_devices(user_ids) do
    PushDevice
    |> Ash.Query.filter(is_nil(revoked_at) and user_id in ^user_ids)
    |> Ash.read!(authorize?: false)
  end

  defp payload_for(device, title, body, priority, data) do
    %{
      "to" => device.expo_push_token,
      "title" => title,
      "body" => body,
      "sound" => "default",
      "channelId" => "alerts",
      "priority" => priority,
      "data" => data
    }
  end

  defp deliver(devices, payloads) do
    # Chunk devices and payloads in lock-step: each payload index maps to a
    # specific device, and mixing up the pairing would revoke the wrong
    # token when a batch overflows 100.
    devices
    |> Enum.chunk_every(100)
    |> Enum.zip(Enum.chunk_every(payloads, 100))
    |> Enum.map(fn {device_chunk, payload_chunk} ->
      send_batch(device_chunk, payload_chunk)
    end)

    :ok
  end

  defp send_batch(devices, payloads) do
    payloads
    |> post()
    |> case do
      {:ok, %Req.Response{status: 200, body: %{"data" => results}}} when is_list(results) ->
        devices
        |> Enum.zip(payloads)
        |> Enum.zip(results)
        |> Enum.each(fn {{device, payload}, result} ->
          handle_result(device, payload, result)
        end)

        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.warning("MobilePush: expo push api HTTP #{status}: #{inspect(body)}")
        :ok

      {:error, error} ->
        Logger.warning("MobilePush: expo push api failed: #{inspect(error)}")
        :ok
    end
  rescue
    exception ->
      Logger.warning("MobilePush: send_batch raised: #{Exception.format(:error, exception, __STACKTRACE__)}")

      :ok
  end

  defp post(payloads) do
    options =
      [json: payloads, receive_timeout: 10_000, retry: false]
      |> Keyword.merge(headers())
      |> Keyword.merge(http_opts())

    Req.post("https://exp.host/--/api/v2/push/send", options)
  end

  # ── per-message results ──────────────────────────────────────────────────

  defp handle_result(device, _payload, %{"status" => "ok"}) do
    Ash.update!(device, action: :touch_last_seen, authorize?: false)
  end

  defp handle_result(device, _payload, %{"status" => "error", "details" => %{"error" => "DeviceNotRegistered"}}) do
    Ash.update!(device, action: :revoke, authorize?: false)
  end

  defp handle_result(_device, payload, %{"status" => "error", "message" => message}) do
    Logger.warning("MobilePush: token #{inspect(payload["to"])} rejected: #{message}")
  end

  defp handle_result(_device, _payload, other) do
    Logger.warning("MobilePush: unexpected expo result shape: #{inspect(other)}")
  end

  # ── config ───────────────────────────────────────────────────────────────

  defp headers do
    case Application.get_env(:ops_center, :expo_push_access_token) do
      nil -> []
      token -> [{"Authorization", "Bearer #{token}"}]
    end
  end

  # Test seam: `Req.Test` plug injected via application config (e.g.
  # `Application.put_env(:ops_center, :push_devices_http_opts, plug: MyAppStub)`).
  defp http_opts do
    Application.get_env(@config_domain, @config_key, [])
  end

  # ── copy ─────────────────────────────────────────────────────────────────

  defp priority(:page, "alert"), do: "high"

  # Recovery is a quiet push (§M11) — good news never interrupts.
  defp priority(_tier, "recovery"), do: "normal"

  defp priority(_tier, _kind), do: "normal"

  defp recovery_body(alert) do
    case {alert.first_failed_at, alert.resolved_at} do
      {%DateTime{} = from, %DateTime{} = to} ->
        minutes = div(DateTime.diff(to, from, :second), 60)
        "down for #{format_minutes(minutes)}, resolved #{format_time(to)}"

      _ ->
        "condition cleared"
    end
  end

  defp format_minutes(0), do: "under a minute"
  defp format_minutes(m) when m < 60, do: "#{m} minutes"
  defp format_minutes(m), do: "#{div(m, 60)} hours #{rem(m, 60)} minutes"

  defp format_time(%DateTime{} = dt) do
    padding = fn n -> n |> Integer.to_string() |> String.pad_leading(2, "0") end
    "#{padding.(dt.hour)}:#{padding.(dt.minute)} UTC"
  end

  defp truncate(nil), do: ""

  defp truncate(message) when byte_size(message) <= 220, do: message

  defp truncate(message) do
    binary_part(message, 0, 220) <> "…"
  end
end

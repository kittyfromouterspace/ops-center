defmodule OpsCenter.Agent.DiscordNotifier do
  @moduledoc """
  Unified webhook notification system: Discord, or Slack incoming webhooks.

  Sends notifications via webhooks for:
  - Deploy/build status updates (build started, deploy completed/failed)
  - Monitoring alerts and recoveries
  - Agent analysis findings

  Uses project-specific webhook URL when available, otherwise falls back
  to the system-wide default configured via DISCORD_WEBHOOK_URL.

  Messages are built as Discord bodies; a webhook URL on hooks.slack.com gets
  them in Slack's format instead (B-9, `OpsCenter.Agent.WebhookPayload`). The
  setting names still say "discord": either kind of URL goes in them.
  """

  alias OpsCenter.Agent.ProjectWebhook
  alias OpsCenter.Agent.WebhookPayload
  alias OpsCenter.Domain.Project
  # --- Deploy / Build Notifications ---
  alias OpsCenter.Domain.Secret

  require Logger

  @doc "Notify about a build/deployment status change."
  def notify_deploy(project, deployment, status) do
    case resolve_webhook_url(project) do
      # --- Alert Notifications ---
      nil -> :ok
      webhook_url -> send_deploy_message(webhook_url, project, deployment, status)
    end
  end

  @doc """
  Notify about a monitoring alert firing.

  Routes by tier (proposal §4):
    * `:page`    → admin webhook with `@ops` mention
    * `:notify`  → per-project webhook, no mention
    * `:dashboard` → silently skipped (visible on `/drift` only)
  """
  def notify_alert(alert) do
    tier = alert_tier(alert)

    case tier do
      :dashboard ->
        :ok

      :page ->
        case default_webhook_url() do
          nil -> :ok
          webhook_url -> send_alert_message(webhook_url, alert, :page)
        end

      :notify ->
        # Try per-project webhook first, fall back to default
        webhook_url = resolve_alert_webhook(alert)

        case webhook_url do
          nil -> :ok
          url -> send_alert_message(url, alert, :notify)
        end
    end
  end

  @doc "Notify about a monitoring alert recovering."
  def notify_recovery(alert) do
    tier = alert_tier(alert)

    case tier do
      :dashboard -> :ok
      _ -> do_notify_recovery(alert)
    end
  end

  @doc """
  B-2621 switch: deliver a SITUATION page or notify.

  The situation queue ranks and owns — this message is about the situation,
  not one alert. `:page` goes to the admin webhook with the @ops mention;
  `:notify` to the default webhook without one. Best-effort like the rest.
  """
  def notify_situation(kind, title, body) when kind in [:page, :notify] do
    case default_webhook_url() do
      nil -> :ok
      webhook_url -> send_situation_message(webhook_url, kind, title, body)
    end
  end

  defp send_situation_message(webhook_url, kind, title, body) do
    {emoji, color, content} =
      case kind do
        :page -> {"🔴", 0xE74C3C, "@ops — situation reached P1"}
        _ -> {"🟡", 0xF39C12, nil}
      end

    embed = %{
      title: "#{emoji} #{title}",
      description: String.slice(body || "", 0, 500),
      color: color,
      footer: %{text: "situation queue — per-situation notification (B-2621)"},
      timestamp: DateTime.to_iso8601(DateTime.utc_now())
    }

    payload = %{embeds: [embed]}
    payload = if content, do: Map.put(payload, :content, content), else: payload
    send_webhook(webhook_url, payload)
  end

  @doc """
  B-2621 switch: the daily P3/P4 digest — one quiet message listing the
  day's digest lines. Returns `:ok` when it sent, `:skip` when no webhook
  is configured (the caller leaves its rows undelivered so it retries).
  """
  def notify_situation_digest(title, body) do
    case default_webhook_url() do
      nil ->
        :skip

      webhook_url ->
        embed = %{
          title: "📋 #{title}",
          description: String.slice(body || "", 0, 1800),
          color: 0x95A5A6,
          footer: %{text: "situation queue — daily digest (B-2621)"},
          timestamp: DateTime.to_iso8601(DateTime.utc_now())
        }

        send_webhook(webhook_url, %{embeds: [embed]})
        :ok
    end
  end

  defp do_notify_recovery(alert) do
    tier = alert_tier(alert)

    case tier do
      :page ->
        case default_webhook_url() do
          nil -> :ok
          webhook_url -> send_recovery_message(webhook_url, alert, :page)
        end

      :notify ->
        webhook_url = resolve_alert_webhook(alert)

        case webhook_url do
          nil -> :ok
          url -> send_recovery_message(url, alert, :notify)
        end

      :dashboard ->
        :ok
    end
  end

  @doc "Notify about an alert suppression expiring in ~10 minutes."
  def send_suppression_expiry(webhook_url, suppression) do
    rule =
      suppression.rule_module
      |> String.replace(~r/^Elixir\./, "")
      |> String.split(".")
      |> List.last()

    scope = suppression.scope_key || "platform"

    embed = %{
      title: "⏰ Suppression Expiring — #{rule} / #{scope}",
      description: "Suppression set to expire at #{format_time(suppression.suppressed_until)}.",
      color: 0xF39C12,
      fields: [
        %{name: "Rule", value: "`#{rule}`", inline: true},
        %{name: "Scope", value: scope, inline: true},
        %{name: "Expires", value: format_time(suppression.suppressed_until), inline: true},
        %{name: "Reason", value: truncate(suppression.reason || "none", 500), inline: false}
      ],
      timestamp: DateTime.to_iso8601(DateTime.utc_now())
    }

    send_webhook(webhook_url, %{embeds: [embed]})
  end

  @doc "Resolve the default webhook URL from config or encrypted secret store."
  def default_webhook_url do
    case Application.get_env(:ops_center, :discord_webhook_url) do
      url when is_binary(url) and url != "" ->
        url

      _ ->
        # Fallback to encrypted secret store (service: "discord", key: "DISCORD_WEBHOOK_OPS")
        case Secret.get_by_service_and_key("discord", "DISCORD_WEBHOOK_OPS",
               authorize?: false,
               not_found_error?: false
             ) do
          {:ok, %{encrypted_value: enc}} when is_binary(enc) ->
            case OpsCenter.Vault.decrypt(enc) do
              {:ok, url} when is_binary(url) and url != "" -> url
              _ -> nil
            end

          _ ->
            nil
        end
    end
  end

  @doc "Send weekly noise report to admin Discord."
  def notify_noise_report(report_text) do
    case default_webhook_url() do
      nil -> :ok
      webhook_url -> send_noise_report(webhook_url, report_text)
    end
  end

  @doc "Notify about agent findings for a specific project."
  def notify_agent_finding(project, finding) do
    case resolve_webhook_url(project) do
      nil -> :ok
      # --- Agent Finding Notifications ---
      webhook_url -> send_agent_message(webhook_url, project, finding)
    end
  end

  @doc "Notify all projects that have webhooks configured about a system-wide finding."
  def notify_all_projects(finding) do
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} ->
        Enum.each(projects, fn project ->
          case ProjectWebhook.url(project) do
            nil -> :ok
            url -> send_agent_message(url, project, finding)
          end
        end)

        # Also send to default webhook if configured and no project matched
        case default_webhook_url() do
          nil ->
            :ok

          url ->
            embed = %{
              title: "🔍 Agent Finding — System",
              description: truncate(finding, 2000),
              color: 0x3498DB,
              timestamp: DateTime.to_iso8601(DateTime.utc_now())
            }

            send_webhook(url, %{embeds: [embed]})
        end

      _ ->
        :ok
    end
  end

  defp resolve_webhook_url(project) do
    ProjectWebhook.url(project) || default_webhook_url()
  end

  defp send_deploy_message(webhook_url, project, deployment, status) do
    {emoji, color} = deploy_style(status)

    embed = %{
      title: "#{emoji} #{status_label(status)} — #{project.name}",
      color: color,
      fields:
        Enum.reject(
          # --- Webhook URL Resolution ---
          [
            %{name: "Version", value: "`#{deployment.version}`", inline: true},
            %{name: "Strategy", value: to_string(deployment.strategy), inline: true},
            if(deployment.error_message,
              do: %{name: "Error", value: truncate(deployment.error_message, 200)}
            ),
            # Private helper: truncate text for Discord embed field limits
            if(deployment.completed_at && deployment.started_at,
              do: %{
                # --- Message Builders ---
                name: "Duration",
                value: format_duration(deployment.started_at, deployment.completed_at),
                inline: true
              }
            )
          ],
          &is_nil/1
        ),
      timestamp: DateTime.to_iso8601(DateTime.utc_now())
    }

    send_webhook(webhook_url, %{embeds: [embed]})
  end

  defp send_alert_message(webhook_url, alert, tier) do
    severity = alert.severity |> to_string() |> String.upcase()

    {emoji, color} =
      case alert.severity do
        :critical -> {"🔴", 0xE74C3C}
        :warning -> {"🟡", 0xF39C12}
        _ -> {"⚪", 0x95A5A6}
      end

    tier_label =
      case tier do
        :page -> "PAGE"
        :notify -> "NOTIFY"
        _ -> "ALERT"
      end

    # Page-tier alerts include @ops mention in the message content
    content =
      if tier == :page do
        "@ops — page-worthy alert fired"
      end

    fields =
      Enum.reject(
        [
          %{name: "Tier", value: tier_label, inline: true},
          %{name: "Type", value: format_alert_type(alert.alert_type), inline: true},
          %{name: "Failures", value: "#{alert.consecutive_failures} consecutive", inline: true},
          if(alert.first_failed_at,
            do: %{name: "Since", value: format_time(alert.first_failed_at), inline: true}
          ),
          slo_field(alert),
          budget_field(alert),
          if(alert.message, do: %{name: "Message", value: truncate(alert.message, 200)}),
          remediation_hint_field(alert),
          recent_decisions_field(alert),
          runbook_field(alert)
        ],
        &is_nil/1
      )

    payload = %{
      embeds: [
        %{
          title: "#{emoji} [#{severity}] #{alert.service_name}",
          color: color,
          fields: fields,
          timestamp: DateTime.to_iso8601(DateTime.utc_now())
        }
      ]
    }

    # Add content (mention) for page-tier
    payload =
      if content do
        Map.put(payload, :content, content)
      else
        payload
      end

    send_webhook(webhook_url, payload)
  end

  defp send_recovery_message(webhook_url, alert, _tier) do
    duration =
      if alert.first_failed_at do
        resolved_at = alert.resolved_at || DateTime.utc_now()
        format_duration(alert.first_failed_at, resolved_at)
      else
        "unknown"
      end

    embed = %{
      title: "✅ [OK] #{alert.service_name}",
      color: 0x2ECC71,
      fields: [
        %{name: "Type", value: format_alert_type(alert.alert_type), inline: true},
        %{name: "Duration", value: duration, inline: true},
        %{
          name: "Failures before recovery",
          value: "#{alert.consecutive_failures}",
          inline: true
        }
      ],
      timestamp: DateTime.to_iso8601(DateTime.utc_now())
    }

    send_webhook(webhook_url, %{embeds: [embed]})
  end

  defp send_noise_report(webhook_url, report_text) do
    embed = %{
      title: "📊 Weekly Noise Report",
      description: truncate(report_text, 4000),
      color: 0x9B59B6,
      timestamp: DateTime.to_iso8601(DateTime.utc_now())
    }

    send_webhook(webhook_url, %{embeds: [embed]})
  end

  defp send_agent_message(webhook_url, project, finding) do
    embed = %{
      title: "🔍 Agent Finding — #{project.name}",
      description: truncate(finding, 2000),
      color: 0x3498DB,
      timestamp: DateTime.to_iso8601(DateTime.utc_now())
    }

    send_webhook(webhook_url, %{embeds: [embed]})
  end

  # Every notification is built as a Discord body; a Slack incoming webhook
  # gets it translated (B-9, `WebhookPayload`). Log lines name the kind,
  # never the URL: the URL is the credential.
  defp send_webhook(url, body) do
    kind = WebhookPayload.kind(url)
    payload = WebhookPayload.for_url(url, body)
    http_opts = Application.get_env(:ops_center, :webhook_http_opts, [])

    Task.Supervisor.start_child(OpsCenter.TaskSupervisor, fn ->
      case Req.post(url, [json: payload, receive_timeout: 10_000] ++ http_opts) do
        {:ok, %{status: status}} when status in 200..299 ->
          :ok

        {:ok, %{status: 429}} ->
          Logger.warning("Notification webhook (#{kind}) rate limited")

        {:ok, %{status: status, body: resp_body}} ->
          Logger.warning("Notification webhook (#{kind}) failed: status=#{status} body=#{inspect(resp_body)}")

        {:error, reason} ->
          Logger.warning("Notification webhook (#{kind}) request failed: #{inspect(reason)}")
      end
    end)
  end

  @doc """
  The push tier for an alert (playbook M1 / §M6): a rule may set `tier` in
  the alert metadata, else it is derived from severity — `:critical` pages,
  `:warning` notifies, the rest stay on the dashboard. Public so the mobile
  push dispatcher (B-160) weights identically to Discord.
  """
  def alert_tier(alert) do
    # Tier is stored in metadata if explicitly set by the rule,
    # otherwise derived from severity.
    case get_in(alert.metadata, ["tier"]) do
      tier when tier in ["page", "notify", "dashboard"] ->
        # --- HTTP ---
        String.to_existing_atom(tier)

      _ ->
        case alert.severity do
          :critical -> :page
          :warning -> :notify
          _ -> :dashboard
        end
    end
  end

  # B-2317: the OWNING project's channel (`Alert.project_id`, written by
  # `Monitoring.Attribution`) instead of guessing a slug from `service_name`.
  # An unowned alert — a host or platform one — goes to the default (admin)
  # webhook: posting one a compute host alert into every project channel on that host
  # would be noise.
  defp resolve_alert_webhook(%{project_id: project_id}) when is_binary(project_id) do
    project_webhook =
      case Project.get(project_id, authorize?: false) do
        {:ok, project} -> ProjectWebhook.url(project)
        # --- Tier Routing Helpers ---
        _ -> nil
      end

    project_webhook || default_webhook_url()
  end

  defp resolve_alert_webhook(_alert), do: default_webhook_url()

  defp runbook_field(alert) do
    case get_in(alert.metadata, ["runbook_path"]) do
      nil ->
        nil

      # The /runbooks endpoint was removed; the path names the file in the
      # ops_center repo (infrastructure/runbooks/) for whoever picks this up.
      path ->
        %{name: "Runbook", value: "`#{path}` (ops_center repo)", inline: false}
    end
  end

  defp slo_field(alert) do
    case get_in(alert.metadata, ["slo_id"]) do
      nil -> nil
      slo -> %{name: "SLO", value: "SLI #{slo}", inline: true}
    end
  end

  defp budget_field(alert) do
    case get_in(alert.metadata, ["budget_remaining_minutes"]) do
      nil ->
        nil

      mins when is_integer(mins) ->
        hours = div(mins, 60)
        rem_mins = rem(mins, 60)
        %{name: "Budget left", value: "~#{hours}h #{rem_mins}m at current burn", inline: true}
    end
  end

  defp remediation_hint_field(alert) do
    case get_in(alert.metadata, ["remediation_hint"]) do
      nil -> nil
      hint -> %{name: "Hint", value: truncate(hint, 300), inline: false}
    end
  end

  defp recent_decisions_field(alert) do
    case get_in(alert.metadata, ["recent_decisions"]) do
      nil ->
        nil

      decisions when is_list(decisions) ->
        lines =
          Enum.map_join(decisions, "\n", fn d ->
            ts = format_time(d[:inserted_at])
            "  #{ts}  #{d[:decision]}"
          end)

        %{name: "Last decisions", value: "```\n#{lines}\n```", inline: false}
    end
  end

  defp deploy_style(:completed), do: {"✅", 0x2ECC71}
  defp deploy_style(:failed), do: {"❌", 0xE74C3C}
  defp deploy_style(:building), do: {"🔨", 0xF39C12}
  defp deploy_style(:deploying), do: {"🚀", 0x3498DB}
  defp deploy_style(_), do: {"📋", 0x95A5A6}

  defp status_label(:completed), do: "Deploy Completed"
  defp status_label(:failed), do: "Deploy Failed"
  defp status_label(:building), do: "Build Started"
  defp status_label(:deploying), do: "Deploying"
  defp status_label(status), do: to_string(status)

  defp format_alert_type(type) do
    type
    |> to_string()
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  # --- Formatting Helpers ---
  defp truncate(nil, _max), do: ""
  defp truncate(text, max) when byte_size(text) <= max, do: text
  defp truncate(text, max), do: String.slice(text, 0, max - 3) <> "..."

  defp format_duration(started_at, completed_at) do
    seconds = DateTime.diff(completed_at, started_at)

    cond do
      seconds < 60 -> "#{seconds}s"
      seconds < 3600 -> "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
      true -> "#{div(seconds, 3600)}h #{div(rem(seconds, 3600), 60)}m"
    end
  end

  defp format_time(nil), do: "N/A"
  defp format_time(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
end

defmodule Mix.Tasks.OpsCenter.SetDiscordWebhook do
  @shortdoc "Set a project's notification webhook URL (Discord or Slack)"

  @moduledoc """
  Set the notification webhook URL for a project: a Discord webhook or a
  Slack incoming webhook (messages are sent in the URL's format).

  ## Usage

      mix ops_center.set_discord_webhook <project_slug> <webhook_url>

  ## Example

      mix ops_center.set_discord_webhook example_app https://discord.com/api/webhooks/...
      mix ops_center.set_discord_webhook example_app https://hooks.slack.com/services/...
  """
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    case args do
      [slug, url] ->
        import OpsCenter.Domain.Project

        Mix.Task.run("app.start", [])

        case by_slug(slug, authorize?: false) do
          {:ok, project} ->
            # Stored encrypted (OpsCenter.Agent.ProjectWebhook), never on the project row.
            case OpsCenter.Agent.ProjectWebhook.put(project, url) do
              :ok ->
                Mix.shell().info("Set notification webhook for #{project.name} (#{project.slug})")

              {:error, reason} ->
                Mix.shell().error("Failed to update: #{inspect(reason)}")
            end

          {:error, reason} ->
            Mix.shell().error("Project not found: #{slug} — #{inspect(reason)}")
        end

      _ ->
        Mix.shell().error("Usage: mix ops_center.set_discord_webhook <project_slug> <webhook_url>")
    end
  end
end

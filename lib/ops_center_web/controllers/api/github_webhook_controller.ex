defmodule OpsCenterWeb.Api.GitHubWebhookController do
  use OpsCenterWeb, :controller

  alias OpsCenter.ControlPlane.BuildIntake
  alias OpsCenter.Domain.Project

  require Logger

  plug OpsCenterWeb.Plugs.VerifyGitHubWebhook

  def handle(conn, params) do
    event = conn |> get_req_header("x-github-event") |> List.first()
    handle_event(conn, event, params)
  end

  defp handle_event(conn, "push", params) do
    ref = params["ref"] || ""
    repo_full_name = get_in(params, ["repository", "full_name"])
    branch = String.replace_prefix(ref, "refs/heads/", "")

    # Find the project — either from webhook verification or by repo lookup
    project = conn.assigns[:webhook_project] || find_project_by_repo(repo_full_name)

    cond do
      is_nil(project) ->
        Logger.warning("GitHub webhook: no project found for repo #{repo_full_name}")
        json(conn, %{status: "ignored", reason: "unknown repository"})

      branch != (project.branch || "main") ->
        json(conn, %{status: "ignored", reason: "not target branch (#{project.branch || "main"})"})

      true ->
        record_intent(conn, project, params, branch)
    end
  end

  defp handle_event(conn, "ping", _params) do
    json(conn, %{status: "pong"})
  end

  defp handle_event(conn, event, _params) do
    json(conn, %{status: "ignored", reason: "unhandled event: #{event}"})
  end

  # The webhook's only job in the declarative model: write the desired
  # state into ProjectIntent and enqueue a build. The reconciler picks
  # it up from there. See docs/future-architecture.md.
  defp record_intent(conn, project, params, branch) do
    # B-732: prefer `after`, which GitHub always sets on a push. `head_commit`
    # is null for pushes whose head is not a commit the event carries (branch
    # deletes, some merge/tag pushes), and the old `|| "unknown"` fallback
    # turned that into a literal "unknown" source_ref — a build queued against
    # a ref that can never resolve.
    sha = get_in(params, ["after"]) || get_in(params, ["head_commit", "id"])
    pusher = get_in(params, ["pusher", "name"]) || "unknown"

    if resolvable_sha?(sha) do
      do_record_intent(conn, project, sha, branch, pusher)
    else
      # A branch delete sends the all-zero SHA; a malformed push may send
      # none. Neither is a buildable fact, so refuse explicitly instead of
      # enqueueing a build that can never resolve.
      Logger.info(
        "GitHub webhook: ignoring push to #{branch} on #{project.slug} by #{pusher} — no resolvable SHA (#{inspect(sha)})"
      )

      json(conn, %{status: "ignored", reason: "no resolvable commit sha", project: project.slug})
    end
  end

  @zero_sha String.duplicate("0", 40)

  defp resolvable_sha?(sha) when is_binary(sha), do: sha != "" and sha != @zero_sha
  defp resolvable_sha?(_), do: false

  defp do_record_intent(conn, project, sha, branch, pusher) do
    Logger.info("GitHub webhook: push to #{branch} on #{project.slug} by #{pusher} (#{String.slice(sha, 0..6)})")

    case BuildIntake.record_push(project, sha, branch) do
      :ok ->
        json(conn, %{
          status: "intent_recorded",
          project: project.slug,
          commit: String.slice(sha, 0..6),
          desired_source_ref: sha,
          message: "Intent updated for #{project.slug}; build enqueued; reconciler will converge."
        })

      :error ->
        conn
        |> put_status(500)
        |> json(%{error: "Failed to record intent or enqueue build"})
    end
  end

  defp find_project_by_repo(nil), do: nil

  defp find_project_by_repo(repo_full_name) do
    case Project
         # authz: webhook, request authenticated by HMAC (VerifyGitHubWebhook)
         |> Ash.read!(authorize?: false)
         |> Enum.find(fn p -> p.repo == repo_full_name end) do
      nil ->
        # Fallback: try matching just the repo name part (e.g., "ops_center" from "org/ops_center")
        repo_name = repo_full_name |> String.split("/") |> List.last()

        case Project.by_slug(repo_name,
               # authz: webhook, request authenticated by HMAC (VerifyGitHubWebhook)
               authorize?: false,
               not_found_error?: false
             ) do
          {:ok, project} -> project
          _ -> nil
        end

      project ->
        project
    end
  end
end

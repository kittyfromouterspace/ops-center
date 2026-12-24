defmodule OpsCenterWeb.Api.CronCheckinController do
  @moduledoc """
  B-42: `POST /api/internal/crons/:cron/checkin` — an app reports a run of a
  job it schedules itself (cron kind `:checkin`).

  ## Who may report what

    * **Only a capability grant**, the runtime grant the metrics channel takes
      (`runtime_heartbeat` with `:heartbeat_write`, delivered to the VM as
      `HEARTBEAT_TOKEN`). The fleet-wide shared bearer is refused with
      `403 grant_required`: every tenant VM may still hold it.
    * **Identity from the grant only.** The cron is looked up in the grant's
      project; a cron of another project, an unknown name or a cron that is not
      a check-in cron are all `404 unknown_cron`, so nothing is revealed.

  ## What is kept

  Body `{"status": "start" | "success" | "fail", "duration_ms"?, "error"?}`.
  Only the status, the duration and an `error` that is a short class name
  (`OpsCenter.Crons.Checkin.error_class/1`) are kept; nothing else from the
  body is stored or logged, because an app may echo personal data. At most
  #{120} pings per grant per minute.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Crons.Checkin
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.Project

  require Ash.Query
  require Logger

  @pings_per_minute 120
  @statuses %{"start" => :start, "success" => :success, "fail" => :fail}

  def create(conn, %{"cron" => name} = params) do
    with {:ok, grant} <- require_grant(conn),
         :ok <- require_capability(grant),
         :ok <- throttle(grant),
         {:ok, status} <- parse_status(params["status"]),
         {:ok, cron} <- find_cron(grant.slug, name),
         {:ok, run} <-
           record(cron, status, %{duration_ms: params["duration_ms"], error: params["error"]}) do
      Logger.info("cron #{cron.name} check-in #{status}: #{run.status}",
        component: "cron",
        project: grant.slug,
        cron: cron.name,
        cron_status: run.status
      )

      conn
      |> put_status(202)
      |> json(%{ok: true, status: run.status})
    else
      {:error, status, reason} ->
        conn
        |> put_status(status)
        |> json(%{ok: false, error: reason})
    end
  end

  defp require_grant(conn) do
    case conn.assigns[:internal_grant] do
      nil -> {:error, 403, "grant_required"}
      grant -> {:ok, grant}
    end
  end

  defp require_capability(%{grant_type: :runtime_heartbeat, capabilities: caps, slug: slug}) when is_binary(slug) do
    if :heartbeat_write in (caps || []), do: :ok, else: {:error, 403, "missing_capability"}
  end

  defp require_capability(_grant), do: {:error, 403, "not_a_runtime_grant"}

  defp parse_status(s) do
    case Map.fetch(@statuses, s) do
      {:ok, status} -> {:ok, status}
      :error -> {:error, 422, "status must be start, success or fail"}
    end
  end

  defp find_cron(slug, name) when is_binary(name) do
    # authz: caller holds this project's runtime_heartbeat grant with :heartbeat_write (checked above); slug comes from the grant, never from the request
    with {:ok, %Project{id: pid}} <-
           Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one(authorize?: false),
         {:ok, %Cron{kind: :checkin} = cron} <-
           Cron
           |> Ash.Query.filter(project_id == ^pid and name == ^name)
           # authz: caller holds this project's runtime_heartbeat grant with :heartbeat_write (checked above); slug comes from the grant, never from the request
           |> Ash.read_one(authorize?: false) do
      {:ok, cron}
    else
      _ -> {:error, 404, "unknown_cron"}
    end
  end

  defp record(cron, status, attrs) do
    case Checkin.record(cron, status, attrs, DateTime.utc_now()) do
      {:ok, run} ->
        {:ok, run}

      {:error, reason} ->
        Logger.warning("CronCheckin: #{cron.name} not recorded: #{inspect(reason)}",
          component: "cron"
        )

        {:error, 500, "not_recorded"}
    end
  end

  @doc false
  def throttle(grant) do
    case OpsCenter.RateLimiter.hit("rl:cron_checkin:grant:#{grant.id}", 60_000, @pings_per_minute) do
      {:allow, _} -> :ok
      _ -> {:error, 429, "at most #{@pings_per_minute} check-ins per minute"}
    end
  end
end

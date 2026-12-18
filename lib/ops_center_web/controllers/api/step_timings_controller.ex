defmodule OpsCenterWeb.Api.StepTimingsController do
  @moduledoc """
  B-2321 P2: harness gate step timings.

  * `POST /api/internal/step_timings` — the gate runner (coding_agent) reports
    one gate run: its steps and total. Idempotent on `(run_ref, step)`.
  * `GET /api/internal/step_timings/:project/:kind` — the stats the runner
    sizes its next gate deadline from: warm and cold run stats, plus any
    timeouts since the last successful run.

  Auth: ONLY a `:gate_runner` capability grant
  (`OPS_CENTER_STEP_TIMINGS_TOKEN`, delivered by EnvBuilder to projects with
  `"GATE_TIMINGS" => "enabled"`), carrying `:record_step_timings` to post and
  `:read_step_timings` to read. The shared `INTERNAL_API_TOKEN` is refused
  with 403: every VM holds it, and a tenant VM must not be able to shape the
  harness's deadlines.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.StepTimings

  require Logger

  plug :authorize, :record_step_timings when action in [:create]
  plug :authorize, :read_step_timings when action in [:show]

  @kinds ~w(gate build)

  def create(conn, params) do
    case StepTimings.gate_rows(params) do
      {:ok, rows} ->
        inserted = StepTimings.record(rows)
        conn |> put_status(:created) |> json(%{ok: true, rows: length(rows), inserted: inserted})

      {:error, reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid", message: reason})
    end
  end

  def show(conn, %{"project" => project, "kind" => kind} = params) when kind in @kinds do
    opts = [
      days: int_param(params["days"], 30, 1..90),
      last: int_param(params["last"], 20, 1..200)
    ]

    json(conn, %{
      project: project,
      kind: kind,
      warm: StepTimings.stats(project, kind, Keyword.put(opts, :cold, false)),
      cold: StepTimings.stats(project, kind, Keyword.put(opts, :cold, true)),
      timeouts: StepTimings.recent_timeouts(project, kind, days: opts[:days])
    })
  end

  def show(conn, _params) do
    conn |> put_status(:not_found) |> json(%{error: "unknown kind"})
  end

  defp int_param(nil, default, _range), do: default

  defp int_param(value, default, range) do
    case Integer.parse(to_string(value)) do
      {n, ""} -> if n in range, do: n, else: default
      _ -> default
    end
  end

  @doc false
  def authorize(conn, capability) do
    case conn.assigns[:internal_grant] do
      %{grant_type: :gate_runner, capabilities: caps} = grant ->
        if capability in (caps || []), do: conn, else: forbidden(conn, grant.subject)

      %{subject: subject} ->
        forbidden(conn, subject)

      nil ->
        forbidden(conn, "shared-bearer")
    end
  end

  defp forbidden(conn, subject) do
    Logger.warning("StepTimings: refused #{conn.method} #{conn.request_path} for credential #{subject}")

    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: "requires a gate_runner capability grant"})
    |> halt()
  end
end

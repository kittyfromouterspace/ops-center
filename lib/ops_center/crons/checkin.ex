defmodule OpsCenter.Crons.Checkin do
  @moduledoc """
  B-42: check-ins for crons an app schedules itself (kind `:checkin`).

  The app runs the job and reports `start`, `success` or `fail`
  (`OpsCenterWeb.Api.CronCheckinController`); OpsCenter only records it and
  alerts when a report is late or says the run failed
  (`OpsCenter.Monitoring.Rules.CronCheckinLate`).

  A ping belongs to the newest slot at or before now + #{60} s, so a job that
  starts a little early still counts for its slot. One `CronRun` per (cron,
  slot) with trigger `:checkin` — the existing identity makes repeated pings
  idempotent. A `success`/`fail` closes the newest `running` check-in of the
  last 24 h when there is one, so a long job's result lands on the slot it
  started on.

  Rows keep the status, timings and at most a short error *class*; anything
  else the app sends is dropped (GDPR: an app may echo personal data).
  """

  alias OpsCenter.Crons.Schedule
  alias OpsCenter.Domain.CronRun

  require Ash.Query

  @early_s 60
  @close_window_s 86_400
  @class ~r/\A[A-Za-z0-9_.:-]{1,64}\z/

  @type status :: :start | :success | :fail

  @doc "The slot a ping at `now` belongs to (UTC), or nil for an unschedulable spec."
  @spec slot_for(map(), DateTime.t()) :: DateTime.t() | nil
  def slot_for(cron, now), do: Schedule.slot_at_or_before(cron, DateTime.shift(now, second: @early_s))

  @doc "A short error class (e.g. `PDOException`), or nil for anything else."
  @spec error_class(term()) :: String.t() | nil
  def error_class(e) when is_binary(e), do: if(Regex.match?(@class, e), do: e)
  def error_class(_), do: nil

  @doc """
  Records one ping. `attrs` may hold `:duration_ms` and `:error`; nothing
  else is read.
  """
  @spec record(map(), status(), map(), DateTime.t()) :: {:ok, struct()} | {:error, term()}
  def record(%{kind: :checkin} = cron, status, attrs, now) when status in [:start, :success, :fail] do
    case slot_for(cron, now) do
      nil -> {:error, :unschedulable}
      slot -> do_record(cron, status, attrs, slot, now)
    end
  end

  def record(%{kind: :checkin}, _status, _attrs, _now), do: {:error, :invalid_status}
  def record(_cron, _status, _attrs, _now), do: {:error, :not_a_checkin_cron}

  defp do_record(cron, :start, _attrs, slot, now) do
    fields = %{status: :running, started_at: now, finished_at: nil, duration_ms: nil, error: nil}

    case at_slot(cron, slot) do
      nil -> create(cron, slot, fields)
      run -> CronRun.checkin(run, fields, authorize?: false)
    end
  end

  defp do_record(cron, status, attrs, slot, now) do
    here = at_slot(cron, slot)
    # The slot's own open run first, then a long job's (started at an earlier
    # slot), then whatever row the slot already has.
    target = (match?(%{status: :running}, here) && here) || open_run(cron, now) || here

    fields = %{
      status: if(status == :success, do: :succeeded, else: :failed),
      finished_at: now,
      duration_ms: duration(attrs, target, now),
      error: if(status == :fail, do: error_class(Map.get(attrs, :error)))
    }

    case target do
      nil -> create(cron, slot, Map.put(fields, :started_at, now))
      run -> CronRun.checkin(run, fields, authorize?: false)
    end
  end

  defp duration(attrs, target, now) do
    case Map.get(attrs, :duration_ms) do
      ms when is_integer(ms) and ms >= 0 ->
        ms

      _ ->
        case target do
          %{status: :running, started_at: %DateTime{} = at} ->
            max(DateTime.diff(now, at, :millisecond), 0)

          _ ->
            nil
        end
    end
  end

  defp create(cron, slot, fields) do
    attrs =
      Map.merge(
        %{cron_id: cron.id, project_id: cron.project_id, slot_at: slot, trigger: :checkin},
        fields
      )

    case CronRun.start(attrs, authorize?: false) do
      {:ok, run} ->
        {:ok, run}

      # Two pings for one slot at once: the identity kept one row; update it.
      {:error, _} = err ->
        case at_slot(cron, slot) do
          nil -> err
          run -> CronRun.checkin(run, Map.delete(fields, :started_at), authorize?: false)
        end
    end
  end

  defp at_slot(cron, slot) do
    CronRun
    |> Ash.Query.filter(cron_id == ^cron.id and trigger == :checkin and slot_at == ^slot)
    |> Ash.read_one!(authorize?: false)
  end

  defp open_run(cron, now) do
    since = DateTime.shift(now, second: -@close_window_s)

    CronRun
    |> Ash.Query.filter(cron_id == ^cron.id and trigger == :checkin and status == :running and started_at >= ^since)
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end
end

defmodule OpsCenter.Crons.Schedule do
  @moduledoc """
  B-21: the slot arithmetic for project crons. Pure; no I/O.

  `decide/2` answers, for one cron at one minute, what the tick should do with
  the newest slot at or before `now`:

    * `{:run, slot, :schedule}` — the slot just passed (within `@on_time_s`);
    * `{:run, slot, :catch_up}` — it was missed (the scheduler was down), the
      cron says `catch_up: :latest`, and it is younger than `catch_up_window_s`;
    * `{:missed, slot}` — missed and not caught up; recorded, not run;
    * `{:paused, slot}` — the cron is paused; the cursor advances silently, so
      resuming does not replay the pause;
    * `:idle` — nothing new since the cursor (`last_slot_at`, or the cron's
      creation for a cron that has never acted).

  Only the newest slot is ever considered: an outage of a day on a per-minute
  cron yields one missed (or caught-up) slot, never a burst of 1,440.

  Slots are computed in the cron's time zone (`Oban.Cron.Expression` with the
  `Tz` database) and returned in UTC. A slot that falls into a DST gap runs at
  the first valid minute after it, once.
  """

  alias Oban.Cron.Expression

  # A tick runs every minute; a slot younger than this is "on time" even when
  # the tick itself ran a little late.
  @on_time_s 90

  @type decision ::
          :idle
          | {:run, DateTime.t(), :schedule | :catch_up}
          | {:missed, DateTime.t()}
          | {:paused, DateTime.t()}

  @spec decide(map(), DateTime.t()) :: decision()
  def decide(cron, now) do
    slot = latest_slot(cron, now)
    cursor = cursor(cron)

    cond do
      is_nil(slot) ->
        :idle

      not is_nil(cursor) and DateTime.compare(slot, cursor) != :gt ->
        :idle

      cron.paused ->
        {:paused, slot}

      DateTime.diff(now, slot, :second) <= @on_time_s ->
        {:run, slot, :schedule}

      cron.catch_up == :latest and DateTime.diff(now, slot, :second) <= cron.catch_up_window_s ->
        {:run, slot, :catch_up}

      true ->
        {:missed, slot}
    end
  end

  @doc "The next slot strictly after `now`, in UTC; nil for an invalid spec."
  @spec next_at(map(), DateTime.t()) :: DateTime.t() | nil
  def next_at(cron, now) do
    with {:ok, expr} <- parse(cron.schedule),
         {:ok, local} <- DateTime.shift_zone(now, cron.timezone),
         %DateTime{} = next <- Expression.next_at(expr, local) do
      DateTime.shift_zone!(next, "Etc/UTC")
    else
      _ -> nil
    end
  end

  @doc "Checks a schedule and time zone the way the resource accepts them."
  @spec validate(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate(schedule, timezone) do
    with {:ok, _} <- parse(schedule),
         {:ok, _} <- DateTime.shift_zone(DateTime.utc_now(), timezone || "") do
      :ok
    else
      {:error, :reboot} ->
        {:error, "@reboot is not a schedule a control plane can honour"}

      {:error, :time_zone_not_found} ->
        {:error, "unknown time zone #{inspect(timezone)}"}

      {:error, :utc_only_time_zone_database} ->
        {:error, "no time zone database configured"}

      {:error, %{} = e} ->
        {:error, "invalid schedule #{inspect(schedule)}: #{Exception.message(e)}"}

      {:error, other} ->
        {:error, "invalid schedule or time zone: #{inspect(other)}"}
    end
  end

  @doc """
  The newest slot at or before `now`, in UTC; nil for an invalid spec. Used
  by check-ins (B-42) to place a ping and to find the slot due past grace.
  """
  @spec slot_at_or_before(map(), DateTime.t()) :: DateTime.t() | nil
  def slot_at_or_before(cron, now), do: latest_slot(cron, now)

  # The newest slot at or before `now`. Expression.last_at/2 truncates its
  # argument to the minute and returns the newest match strictly before that,
  # so asking one minute ahead includes the current minute's slot.
  defp latest_slot(cron, now) do
    with {:ok, expr} <- parse(cron.schedule),
         {:ok, local} <- DateTime.shift_zone(DateTime.shift(now, minute: 1), cron.timezone) do
      expr |> Expression.last_at(local) |> DateTime.shift_zone!("Etc/UTC")
    else
      _ -> nil
    end
  end

  defp cursor(%{last_slot_at: %DateTime{} = at}), do: at
  defp cursor(%{inserted_at: %DateTime{} = at}), do: at
  defp cursor(_), do: nil

  defp parse(schedule) when is_binary(schedule) do
    case Expression.parse(schedule) do
      {:ok, %{reboot?: true}} -> {:error, :reboot}
      other -> other
    end
  end

  defp parse(_), do: {:error, :missing}
end

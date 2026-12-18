defmodule OpsCenterWeb.Api.BackupStatusController do
  @moduledoc """
  Ingests the nightly database-backup outcome (B-821).

  ## Why this exists — the pull path could never have worked

  `OpsCenter.Infrastructure.BackupManager` tried to SSH to the backup host and
  `cat` its status file. Three things were wrong with that at once, and all three
  were silent:

    * there is **no `ssh` binary in the ops_center VM**, so every call failed with
      `{:command_not_found, "ssh not found in PATH"}` — visible only as a
      `Logger.warning` at 02:30 each night;
    * `FC_DEFAULT_HOST` was `an old host`, decommissioned 2026-06-17 and no longer
      resolvable, so even with an ssh client it pointed at nothing;
    * on success it only broadcast to PubSub — nothing ever wrote
      `Database.last_backup_at`, which is why that column was `nil` for **every**
      database while three LiveViews rendered it.

  Meanwhile `pg_dump` on the replica had been failing for the two largest
  databases for two weeks (recovery conflicts, fixed separately), and the run
  still uploaded the incomplete set to Tarsnap and reported success.

  So this inverts the direction to match manifest §1.4 — **reality reports
  itself**. The backup script already knows exactly which databases it dumped;
  it now says so, over the same `INTERNAL_API_TOKEN` bearer and the same
  `:internal_api` pipeline the db voter witness prober (B-118) and the
  project-node reporter (B-436) already use.

  ## Contract

  Body is the `last-backup.json` the script already writes:

      {"status": "completed",
       "timestamp": "20260730T090406Z",
       "databases": ["blog", "example_app", …],   # SUCCESSFUL dumps only
       "local_size_bytes": 2831680047}

  `databases` is the load-bearing field and must contain **only** databases that
  dumped successfully. Each one gets `last_backup_at` advanced; every other
  database ages out on its own and alerts individually (`BackupStale`). That is
  deliberate — an aggregate "backup ok" flag is precisely the signal that lied
  for two weeks.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.Database

  require Logger

  def report(conn, params) do
    with {:ok, names} <- fetch_databases(params),
         {:ok, at} <- fetch_timestamp(params) do
      {ok, failed} = record_all(names, at)

      if failed != [] do
        Logger.warning("backup_status: could not record #{inspect(failed)}")
      end

      json(conn, %{status: "ok", recorded: ok, failed: failed})
    else
      {:error, msg} ->
        conn |> put_status(:bad_request) |> json(%{error: msg})
    end
  end

  defp record_all(names, at) do
    Enum.reduce(names, {[], []}, fn name, {ok, failed} ->
      # authz: internal API (VerifyInternalToken); backup reporter has no user actor
      case Database.record_backup(%{name: name, last_backup_at: at}, authorize?: false) do
        {:ok, _} -> {[name | ok], failed}
        {:error, _} -> {ok, [name | failed]}
      end
    end)
  end

  # A run that dumped nothing is not a successful run, and must not be accepted
  # as one — it would silently advance nothing while returning 200.
  defp fetch_databases(params) do
    case Map.get(params, "databases") do
      [_ | _] = names ->
        case Enum.filter(names, &(is_binary(&1) and &1 != "")) do
          [] -> {:error, "databases_empty"}
          clean -> {:ok, clean}
        end

      _ ->
        {:error, "missing_or_empty:databases"}
    end
  end

  # The script stamps `20260730T090406Z`; accept ISO8601 too so a future reporter
  # is not forced into the compact form. Absent timestamp = now, since the report
  # arrives at the end of the run.
  defp fetch_timestamp(params) do
    case Map.get(params, "timestamp") do
      nil -> {:ok, now()}
      ts when is_binary(ts) -> parse_timestamp(ts)
      _ -> {:error, "invalid:timestamp"}
    end
  end

  defp parse_timestamp(ts) do
    with :error <- iso8601(ts),
         :error <- compact(ts) do
      {:error, "unparseable:timestamp"}
    else
      {:ok, dt} -> {:ok, DateTime.truncate(dt, :second)}
    end
  end

  defp iso8601(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  # "20260730T090406Z" → 2026-07-30T09:04:06Z
  defp compact(ts) do
    case Regex.run(~r/^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/, ts) do
      [_, y, mo, d, h, mi, s] ->
        with {:ok, date} <- Date.new(int(y), int(mo), int(d)),
             {:ok, time} <- Time.new(int(h), int(mi), int(s)),
             {:ok, naive} <- NaiveDateTime.new(date, time) do
          {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp int(s), do: String.to_integer(s)

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)
end

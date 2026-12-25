defmodule OpsCenter.Insight.SituationNotifier do
  @moduledoc """
  B-2621 part 2: notify per SITUATION instead of per alert (shadow).

  The per-alert path pages once per alert per rule tier: the 11-07 Falco
  storm sent ~28 notifications for one sudoers change, while a 3-day DNS
  outage of warning-level lines paged nothing. The situation queue already
  groups, ranks (`Scorer`) and knows ownership. This decides what a
  situation-based notifier WOULD send:

    * **P1 → page** when a situation first reaches P1, and a reminder every
      `@page_reminder_s` (24 h) while it stays P1 — unless every project in it
      is a test environment and none of its alerts is a total outage (B-64,
      `EnvironmentPolicy.max_route/2`): then it notifies like a P2;
    * **P2 → notify once**, and again only when it worsens (from P3/P4);
    * **P3 / P4 → one daily digest** line per situation per UTC day;
    * **silent** while `in_flight` or `acked` (B-2493), or while the owner has
      it as `investigating` (B-2620): someone is already on it.

  Mode (`config :ops_center, :situation_notifications`): `:shadow` (default)
  records each would-send as a `SituationNotification` row and delivers
  nothing; `:off` skips it.

  **`:authoritative` is the switch (B-2621).** The owner's decision, taken
  once the replay benchmark passed (it did: 8/8 incidents caught, ~1.25
  false-P1/day, 2026-11-13) and a shadow week looked right. In this mode:

    * every decision is recorded with `mode: :live`;
    * a page or notify is DELIVERED immediately (Discord + admin push), and
      the row's `delivered_at` is stamped so the audit trail says what was
      actually sent;
    * digest lines are recorded undelivered; `Jobs.SituationDigest` sends
      ONE Discord digest per UTC day and marks the rows;
    * the per-alert path STANDS DOWN (`Monitoring.maybe_notify/4` checks
      `authoritative?/0` first) — no per-alert Discord/push announces, and
      since recoveries only fire for announced firings, they go quiet too.

  ROLLBACK is the same one line: set the config back to `:shadow` and
  redeploy; the per-alert path resumes announcing on the next tick.

  The last row per situation key is the notifier's memory. `decide/3` is pure.
  """

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.Agent.MobilePush
  alias OpsCenter.Insight.Replay.Incidents
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationNotification
  alias OpsCenter.Monitoring.EnvironmentPolicy
  alias OpsCenter.Repo

  require Ash.Query
  require Logger

  @band_rank %{"P1" => 1, "P2" => 2, "P3" => 3, "P4" => 4}
  @page_reminder_s 24 * 3600
  @silent_ownership ~w(in_flight acked)

  @doc "`:shadow` (default), `:authoritative` (the switch delivers), or `:off`."
  def mode, do: Application.get_env(:ops_center, :situation_notifications, :shadow)

  @doc "True when situation notifications have replaced the per-alert announce."
  def authoritative?, do: mode() == :authoritative

  @doc """
  What to send for one situation (pure), given the last row logged for its
  key (or nil): `{kind, reason}` or `:none`.
  """
  @spec decide(map(), map() | nil, DateTime.t()) ::
          {:page | :notify | :digest, :new | :worsened | :reminder | :daily} | :none
  def decide(s, last, now) do
    cond do
      to_string(s.ownership) in @silent_ownership -> :none
      s.status == :investigating -> :none
      # B-64: a situation on test environments only pages only for a total outage.
      s.band == "P1" and Map.get(s, :max_route) == :notify -> notify(last)
      s.band == "P1" -> page(last, now)
      s.band == "P2" -> notify(last)
      s.band in ["P3", "P4"] -> digest(last, now)
      true -> :none
    end
  end

  defp page(nil, _now), do: {:page, :new}

  defp page(%{kind: :page, inserted_at: at}, now),
    do: if(DateTime.diff(now, at) >= @page_reminder_s, do: {:page, :reminder}, else: :none)

  defp page(_lower, _now), do: {:page, :worsened}

  defp notify(nil), do: {:notify, :new}
  defp notify(%{kind: :digest}), do: {:notify, :worsened}
  # Already announced at P2, or paged at P1 (P2 after P1 is an improvement).
  defp notify(_), do: :none

  defp digest(%{kind: :digest, inserted_at: at}, now) do
    if Date.compare(DateTime.to_date(at), DateTime.to_date(now)) == :eq,
      do: :none,
      else: {:digest, :daily}
  end

  defp digest(_, _now), do: {:digest, :daily}

  @doc """
  One pass after a correlation run: decide for every open situation; in
  `:authoritative` mode deliver pages/notifies immediately (digests wait for
  the daily job). Never raises; returns the number of rows written.
  """
  @spec run(DateTime.t()) :: non_neg_integer()
  def run(now \\ DateTime.utc_now()) do
    if mode() == :off do
      0
    else
      {:ok, open} = Situation.open(authorize?: false)
      last = last_by_key(Enum.map(open, & &1.key))
      live? = authoritative?()

      envs =
        open
        |> Enum.flat_map(&(&1.projects || []))
        |> Enum.uniq()
        |> EnvironmentPolicy.environments_for_slugs()

      open
      |> Enum.map(&Map.put(&1, :max_route, max_route(&1, envs)))
      |> Enum.flat_map(fn s ->
        case decide(s, Map.get(last, s.key), now) do
          :none ->
            []

          {kind, reason} ->
            # B-2621 switch: pages and notifies interrupt now; digest lines
            # ride the daily digest job. Delivery is best-effort — the row
            # (the notifier's memory and the audit trail) is written either way.
            if live? and kind in [:page, :notify], do: deliver(kind, s)
            [record(s, kind, reason)]
        end
      end)
      |> Enum.count(&match?({:ok, _}, &1))
    end
  rescue
    e ->
      Logger.warning("Insight.SituationNotifier failed: #{Exception.message(e)}")
      0
  end

  defp max_route(s, envs) do
    entities = Enum.uniq((s.entities || []) ++ (s.root_entities || []))
    EnvironmentPolicy.max_route(Enum.map(s.projects || [], &Map.get(envs, &1)), entities)
  end

  defp deliver(kind, s) do
    title = String.slice("#{s.band} · #{s.title || s.key}", 0, 80)
    body = "score #{s.score} · #{(s.projects || []) |> Enum.take(5) |> Enum.join(", ")}"

    DiscordNotifier.notify_situation(kind, title, body)
    MobilePush.notify_situation(kind, title, body)
  rescue
    e -> Logger.warning("SituationNotifier delivery failed: #{Exception.message(e)}")
  end

  defp record(s, kind, reason) do
    delivered =
      if authoritative?() and kind in [:page, :notify],
        do: DateTime.truncate(DateTime.utc_now(), :second)

    SituationNotification.create(
      %{
        situation_id: s.id,
        situation_key: s.key,
        kind: kind,
        reason: reason,
        band: s.band,
        score: s.score,
        title: s.title,
        ownership: to_string(s.ownership),
        entities: Enum.uniq((s.entities || []) ++ (s.root_entities || [])),
        mode: if(authoritative?(), do: :live, else: :shadow),
        delivered_at: delivered
      },
      authorize?: false
    )
  end

  defp last_by_key([]), do: %{}

  defp last_by_key(keys) do
    SituationNotification
    |> Ash.Query.filter(situation_key in ^keys)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read!(authorize?: false)
    |> Enum.reduce(%{}, fn r, acc -> Map.put_new(acc, r.situation_key, r) end)
  end

  # --- the shadow week -----------------------------------------------------

  @doc """
  The shadow comparison over `[from, to]`.

    * `per_day`: notifications the per-alert path actually SENT
      (`alert_notifications` rows) next to what the situation path WOULD have
      sent (pages + notifies, plus one digest message on a day with any
      digest line).
    * `incidents`: for each known incident in the window, whether each path
      reached it: the alert path if it sent a notification for an alert
      matching the incident during its window; the situation path if it would
      have paged or notified a matching situation in the window.
  """
  @spec shadow_report(DateTime.t(), DateTime.t(), [map()]) :: map()
  def shadow_report(from, to, incidents \\ Incidents.all()) do
    rows =
      SituationNotification
      |> Ash.Query.filter(inserted_at >= ^from and inserted_at <= ^to)
      |> Ash.read!(authorize?: false)

    sent = alert_sends(from, to)

    %{
      from: from,
      to: to,
      per_day: per_day(rows, sent),
      incidents:
        incidents
        |> Enum.filter(&(DateTime.compare(&1.stop, from) != :lt and DateTime.compare(&1.start, to) != :gt))
        |> Enum.map(&compare_incident(&1, rows, sent))
    }
  end

  @doc false
  def per_day(rows, sent) do
    days =
      (Enum.map(rows, &day(&1.inserted_at)) ++ Enum.map(sent, &day(&1.sent_at)))
      |> Enum.uniq()
      |> Enum.sort()

    Map.new(days, fn d ->
      mine = Enum.filter(rows, &(day(&1.inserted_at) == d))
      pages = Enum.count(mine, &(&1.kind == :page))
      notifies = Enum.count(mine, &(&1.kind == :notify))
      digest = if Enum.any?(mine, &(&1.kind == :digest)), do: 1, else: 0

      {d,
       %{
         alert_path_sent: Enum.count(sent, &(day(&1.sent_at) == d)),
         situation_path: pages + notifies + digest,
         pages: pages,
         notifies: notifies,
         digest_lines: Enum.count(mine, &(&1.kind == :digest))
       }}
    end)
  end

  @doc false
  def compare_incident(inc, rows, sent) do
    in_window? = fn t ->
      DateTime.compare(t, inc.start) != :lt and DateTime.compare(t, inc.stop) != :gt
    end

    matches? = fn ents -> Enum.any?(inc.match, fn set -> Enum.all?(set, &(&1 in ents)) end) end

    situation =
      Enum.any?(
        rows,
        &(&1.kind in [:page, :notify] and in_window?.(&1.inserted_at) and matches?.(&1.entities))
      )

    alert = Enum.any?(sent, &(in_window?.(&1.sent_at) and matches?.(&1.entities)))

    %{
      name: inc.name,
      alert_path: alert,
      situation_path: situation,
      verdict:
        case {alert, situation} do
          {true, true} -> :both
          {true, false} -> :alert_path_only
          {false, true} -> :situation_path_only
          {false, false} -> :neither
        end
    }
  end

  # Each real send with the entities of the alert it was about (the alert's
  # latest alert_fired signal at or before the send).
  defp alert_sends(from, to) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT n.sent_at,
               (SELECT s.entities FROM signals s
                 WHERE s.kind = 'alert_fired' AND s.source_ref = 'alerts:' || n.alert_id::text
                   AND s.observed_at <= n.sent_at
                 ORDER BY s.observed_at DESC LIMIT 1)
        FROM alert_notifications n
        WHERE n.sent_at BETWEEN $1 AND $2
        """,
        [from, to],
        timeout: 60_000
      )

    Enum.map(rows, fn [at, ents] -> %{sent_at: utc(at), entities: ents || []} end)
  end

  defp day(%DateTime{} = t), do: t |> DateTime.to_date() |> Date.to_iso8601()

  defp utc(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
  defp utc(%DateTime{} = d), do: d

  @doc false
  def band_rank(b), do: Map.get(@band_rank, b, 5)
end

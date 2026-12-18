defmodule OpsCenter.Monitoring.NotificationBackoffTest do
  @moduledoc """
  B-1067 — Discord volume.

  Measured over the 7 days to 2026-08-11: 2,362 messages, 1,668 of them
  `alert_fired`. Eight alert scopes produced 1,450 of them. `meilisearch_memory_high`
  on server4 sent **381 messages from a single alert row**, roughly one every 20
  minutes for five days, against a 30-minute cooldown that was supposed to prevent
  exactly that.

  Two defects, tested here as two behaviours:

    * the cooldown was reset by a resolve, so it only ever applied to an alert that
      stayed continuously open — 627 of 1,590 consecutive re-fires (39%) landed
      inside the cooldown window and notified anyway;
    * one flat interval cannot serve both a problem five minutes old and one five
      days old, and the second is where the volume is.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring

  @base 30

  describe "backoff_for_count/2 — the interval widens with what we've already said" do
    test "a new problem keeps the configured cooldown" do
      assert Monitoring.backoff_for_count(0, @base) == @base
      assert Monitoring.backoff_for_count(1, @base) == @base
    end

    test "a repeat offender is spoken about less often" do
      assert Monitoring.backoff_for_count(2, @base) == 120
      assert Monitoring.backoff_for_count(4, @base) == 120
      assert Monitoring.backoff_for_count(5, @base) == 360
      assert Monitoring.backoff_for_count(9, @base) == 360
      assert Monitoring.backoff_for_count(10, @base) == 720
      assert Monitoring.backoff_for_count(500, @base) == 720
    end

    test "it is monotonic — more noise never buys a shorter interval" do
      intervals = for n <- 0..30, do: Monitoring.backoff_for_count(n, @base)
      assert intervals == Enum.sort(intervals)
    end

    test "it is bounded — nothing is ever silenced permanently" do
      # An unresolved alert still speaks twice a day, and stays on /drift
      # continuously regardless. M1: the dashboard is rich, the phone is silent.
      assert Monitoring.backoff_for_count(1_000_000, @base) == 720
    end

    test "the first tier honours a reconfigured cooldown rather than hardcoding 30" do
      assert Monitoring.backoff_for_count(0, 5) == 5
      assert Monitoring.backoff_for_count(0, 90) == 90
    end

    # The live case. At ~20 min between crossings, the old flat cooldown was
    # bypassed entirely by the resolve in between; with the fix the first repeats
    # are held 30 min, then 2 h, then 6 h, then 12 h.
    test "the server4 meilisearch_memory_high shape collapses" do
      day_of_messages_before = 24 * 60 / 20

      day_of_messages_after =
        1..100
        |> Enum.reduce_while({0, 0}, fn _, {minutes, sent} ->
          next = minutes + Monitoring.backoff_for_count(sent, @base)
          if next > 24 * 60, do: {:halt, {minutes, sent}}, else: {:cont, {next, sent + 1}}
        end)
        |> elem(1)

      # 30 + 30 + 120 + 120 + 120 + 360 + 360 fills the day: seven messages
      # where the old behaviour sent seventy-two.
      assert day_of_messages_before == 72
      assert day_of_messages_after == 7
      assert day_of_messages_after * 10 <= day_of_messages_before
    end
  end

  describe "announced_this_episode?/1 — recovery is paired with a fire we sent" do
    test "true when we notified at or after this firing began" do
      started = ~U[2026-08-11 10:00:00Z]

      assert Monitoring.announced_this_episode?(%{
               first_failed_at: started,
               notified_at: started
             })

      assert Monitoring.announced_this_episode?(%{
               first_failed_at: started,
               notified_at: ~U[2026-08-11 10:00:05Z]
             })
    end

    test "false when the notification belonged to an EARLIER firing" do
      # Now that notified_at survives a re-open, its presence alone no longer
      # means the operator heard about the problem that is now resolving. Sending
      # a recovery here would make the only message about the incident the one
      # saying it is over.
      refute Monitoring.announced_this_episode?(%{
               first_failed_at: ~U[2026-08-11 10:00:00Z],
               notified_at: ~U[2026-08-11 08:30:00Z]
             })
    end

    test "false when we never notified at all" do
      refute Monitoring.announced_this_episode?(%{
               first_failed_at: ~U[2026-08-11 10:00:00Z],
               notified_at: nil
             })
    end

    test "false on missing fields rather than raising" do
      refute Monitoring.announced_this_episode?(%{})
      refute Monitoring.announced_this_episode?(%{notified_at: ~U[2026-08-11 10:00:00Z]})
    end
  end
end

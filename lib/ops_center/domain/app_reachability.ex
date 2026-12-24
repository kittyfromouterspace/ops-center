defmodule OpsCenter.Domain.AppReachability do
  @moduledoc """
  B-38: whether a replica's APP is reachable, as opposed to its VM.

  `ReplicaState.health` is the fusebox pump: the VM process is alive. On
  2026-12-23 a replica booted with the wrong address: health `ok`, version
  converged, yet the app never sent a heartbeat and the host probe read
  `no_ip`. Two signals tell the app's own state:

    * `app_last_heartbeat_at`: the in-VM heartbeat (BEAM apps; nil for apps
      that never post one);
    * `app_probe_status` / `app_probe_at`: the host's probe of the app over
      the bridge (`ok`, `http_error`, `unreachable`, `no_ip`).

  `reachable/2` is `true` on fresh positive evidence, `false` on a fresh
  negative probe reading without a fresh heartbeat, and `nil` when neither
  signal is fresh (an older fusebox, a disabled prober, stale readings).
  """

  # The app heartbeat lapses into "stale" at the same 300 s AppHeartbeatStale uses.
  @heartbeat_fresh_s 300
  # The reconciler trusts a probe reading for 180 s (@app_probe_max_age_seconds).
  @probe_fresh_s 180

  @negative ~w(no_ip unreachable http_error)

  @doc "true | false | nil for a replica-shaped map (missing keys read as no evidence)."
  def reachable(replica, now \\ DateTime.utc_now()) do
    hb = Map.get(replica, :app_last_heartbeat_at)
    probe = Map.get(replica, :app_probe_status)
    probe_at = Map.get(replica, :app_probe_at)
    probe_fresh = fresh?(probe_at, now, @probe_fresh_s)

    cond do
      fresh?(hb, now, @heartbeat_fresh_s) -> true
      probe_fresh and probe == "ok" -> true
      probe_fresh and probe in @negative -> false
      true -> nil
    end
  end

  @doc "Seconds a probe reading counts as current."
  def probe_fresh_seconds, do: @probe_fresh_s

  defp fresh?(%DateTime{} = ts, now, max), do: DateTime.diff(now, ts, :second) <= max
  defp fresh?(_, _now, _max), do: false
end

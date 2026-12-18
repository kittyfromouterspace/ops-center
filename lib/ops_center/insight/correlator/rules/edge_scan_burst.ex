defmodule OpsCenter.Insight.Correlator.Rules.EdgeScanBurst do
  @moduledoc """
  B-2768 rule `edge_scan_burst`: an IP's repeated edge_scan observations are
  ONE situation rooted at the IP — not a fresh situation per hourly signal.

  The case it exists for (the first night of live notifications): the edge
  scanner emits at most one `edge_scan` per source IP per cooldown hour, but
  each signal was a STANDALONE observation with its own situation key — so
  the notifier's notify-once memory (keyed on situation key) never engaged
  and the same IP re-paged every hour (29 delivered notifies in 16h).

  Window: edge_scan observations sharing a `source_ip:` entity within
  `@window_s` of each other link into one situation rooted at
  `source_ip:<ip>` — a stable key, so notify-once holds and a worsening
  (more domains, higher counts) re-notifies. `edge_scan` stays standalone,
  so a lone scan is still its own situation.
  """

  @window_s 6 * 3600

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, _graph, _changes \\ []) do
    scans = Enum.filter(observations, &edge_scan?(&1))

    for a <- scans,
        b <- scans,
        a.id < b.id,
        ip = shared_ip(a, b),
        gap = gap(a, b),
        gap != nil and abs(gap) <= @window_s do
      %{
        rule: "edge_scan_burst",
        from: a.id,
        to: b.id,
        numbers: %{"ip" => ip, "gap_s" => abs(gap)}
      }
    end
  end

  defp edge_scan?(o), do: o.alert_type == "security" and "edge:scan" in o.entities

  defp shared_ip(a, b) do
    a
    |> ips()
    |> MapSet.intersection(ips(b))
    |> MapSet.to_list()
    |> Enum.sort()
    |> List.first()
  end

  defp ips(o), do: MapSet.new(for("source_ip:" <> ip <- o.entities, do: "source_ip:" <> ip))

  defp gap(a, b) do
    case {a.first_failed_at, b.first_failed_at} do
      {%DateTime{} = x, %DateTime{} = y} -> DateTime.diff(y, x, :second)
      _ -> nil
    end
  end
end

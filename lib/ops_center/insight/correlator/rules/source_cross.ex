defmodule OpsCenter.Insight.Correlator.Rules.SourceCross do
  @moduledoc """
  B-2746 rule `source_cross`: the SAME source IP seen in two different
  security contexts is one situation rooted at the IP.

  The case: an address that is scanning the edge (edge_scan's
  `source_ip:<ip>` entity) AND brute-forcing sshd (`ssh_auth_failure_burst`,
  same entity) — the recon→attack progression the original B-2484 scope
  asked for ("same source IP across hosts/projects").

  Window: observations sharing a `source_ip:` entity within `@window_s` of
  each other (recon rarely stops when the scan ends). Root:
  `source_cross:<ip>` — stable; the same IP recurring reopens it.
  """

  @window_s 30 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, _graph, _changes \\ []) do
    for a <- observations,
        b <- observations,
        a.id < b.id,
        ip = shared_ip(a, b),
        ip != nil,
        gap = gap(a, b),
        gap != nil and abs(gap) <= @window_s do
      %{
        rule: "source_cross",
        from: a.id,
        to: b.id,
        numbers: %{"ip" => ip, "gap_s" => abs(gap)}
      }
    end
  end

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

defmodule OpsCenter.PulseVerdict do
  @moduledoc """
  B-3015: the one-sentence verdict over the Pulse aggregate.

  Composed on the server so the phone and the watch cannot disagree about
  whether the fleet is quiet. The ordering is deliberate: a page outranks a
  degraded upstream, which outranks drift, which outranks agent failures.
  """

  @type tone :: :quiet | :watch | :degraded | :critical

  @spec compose(map(), map() | nil, boolean()) :: %{
          String.t() => String.t()
        }
  def compose(infra, forge, forge_available) do
    alert_tone = infra["alert_tone"]
    active_alerts = infra["active_alerts"] || 0
    drift = infra["drift"] || 0
    down = infra["down"] || 0
    running = running_count(forge)
    failed_today = failed_today(forge)

    cond do
      alert_tone == "error" or down > 0 ->
        verdict(:critical, "PAGES FIRING", "#{down} down · #{active_alerts} active alerts")

      not forge_available ->
        verdict(:degraded, "FORGE UNREACHABLE", "infra counts only — agent dimension hidden")

      paused?(forge) ->
        verdict(
          :degraded,
          "AGENT QUEUE PAUSED",
          "runs are holding — #{running} in flight, resume from Forge"
        )

      drift > 0 or alert_tone == "warning" ->
        verdict(:watch, "DRIFT", "#{drift} drifting · #{active_alerts} alerts")

      failed_today > 2 ->
        verdict(:watch, "AGENTS STRUGGLING", "#{failed_today} failed today · #{running} running")

      true ->
        verdict(
          :quiet,
          "ALL QUIET",
          "#{running} agent#{plural(running)} running · #{drift} drift · #{down} down"
        )
    end
  end

  defp verdict(tone, label, detail) do
    %{
      "tone" => Atom.to_string(tone),
      "label" => label,
      "detail" => detail
    }
  end

  defp running_count(nil), do: 0
  defp running_count(forge), do: length(get(forge, "running") || [])

  defp failed_today(nil), do: 0

  defp failed_today(forge) do
    get_in(forge, ["today", "runs", "failed"]) || 0
  end

  defp paused?(nil), do: false
  defp paused?(forge), do: get(forge, "paused") == true

  defp plural(1), do: ""
  defp plural(_), do: "s"

  # The forge payload is decoded JSON: string keys, maps, occasional nulls.
  defp get(map, key) when is_map(map), do: Map.get(map, key)
  defp get(_, _), do: nil
end

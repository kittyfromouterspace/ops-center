defmodule OpsCenter.Insight.Correlator.Rules.SecurityBurst do
  @moduledoc """
  B-2484 rule `security_burst`: the same security rule hitting repeatedly is
  ONE situation, not N.

  The case it exists for: the 11-07 16:49Z storm — about 28 Falco
  "Read sensitive file untrusted" events over 4 hosts (a visudo run, since
  exempted by B-2615) — paged per event on the old path. On the SOC pipeline
  each event is a `:security` signal; this rule links the signals that share
  a typed rule entity (`falco:<rule>`, `sshd:<rule>`…) within
  `@window_s` of each other, so the burst correlates into a single situation
  rooted at `security_burst:<source>:<rule>` — a key stable across ticks and
  across hosts: the same rule recurring reopens the same situation, and a
  burst spanning 4 hosts is still ONE.

  Benign discount (owner scope 2026-11-08): a burst whose members were
  stamped `benign_change` (correlate_job saw an operator access from a KNOWN
  key plus an Ansible change in the 10 min before the burst) carries that
  hint; the scorer discounts it (Insight.Scorer, benign multiplier). The
  stamping lives in correlate_job because it needs reads; this rule only
  carries `benign` in the edge numbers so the situation's evidence shows it.
  """

  @window_s 5 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, _graph, _changes \\ []) do
    security = Enum.filter(observations, &(&1.alert_type == "security"))

    for a <- security,
        b <- security,
        a.id < b.id,
        rule = shared_rule(a, b),
        gap = gap(a, b),
        gap != nil and abs(gap) <= @window_s do
      benign =
        Map.get(a.metadata, "benign_change") == true and
          Map.get(b.metadata, "benign_change") == true

      %{
        rule: "security_burst",
        from: a.id,
        to: b.id,
        numbers: %{
          "rule" => rule,
          "gap_s" => abs(gap),
          "benign" => benign
        }
      }
    end
  end

  # The typed rule entity the two observations share (`falco:<rule>`).
  defp shared_rule(a, b) do
    a
    |> rule_set()
    |> MapSet.intersection(rule_set(b))
    |> MapSet.to_list()
    |> Enum.sort()
    |> List.first()
  end

  defp rule_set(o), do: MapSet.new(for("falco:" <> r <- o.entities, do: "falco:" <> r))

  defp gap(a, b) do
    case {ts(a), ts(b)} do
      {%DateTime{} = x, %DateTime{} = y} -> DateTime.diff(y, x, :second)
      _ -> nil
    end
  end

  defp ts(o), do: o.first_failed_at || o[:first_failed_at]
end

defmodule OpsCenter.Firewall.NftJson do
  @moduledoc """
  Parses `nft -j list ruleset` output into the `OpsCenter.Firewall.Ruleset`
  model (live mode: the ruleset a host actually has loaded). Expressions the
  parser does not understand become `{:unknown, text}` matches.
  """

  alias OpsCenter.Firewall.Ruleset

  @ignored ~w(counter log comment)

  @doc "Parse decoded nft JSON (`%{\"nftables\" => [...]}`) or its raw text."
  @spec parse(map() | String.t()) :: map()
  def parse(text) when is_binary(text), do: text |> Jason.decode!() |> parse()

  def parse(%{"nftables" => objects}) do
    Enum.reduce(objects, %{chains: %{}, sets: %{}}, fn
      %{"chain" => c}, acc ->
        chain = %{
          hook: c["hook"],
          policy: c["policy"],
          prio: prio(c["prio"]),
          rules: []
        }

        put_in(acc, [:chains, {c["family"], c["table"], c["name"]}], chain)

      %{"set" => s}, acc ->
        elems = s |> Map.get("elem", []) |> Enum.map(&value/1)
        put_in(acc, [:sets, {s["family"], s["table"], s["name"]}], elems)

      %{"rule" => r}, acc ->
        key = {r["family"], r["table"], r["chain"]}

        if Map.has_key?(acc.chains, key),
          do: update_in(acc, [:chains, key, :rules], &(&1 ++ [rule(r["expr"] || [])])),
          else: acc

      _, acc ->
        acc
    end)
  end

  defp prio(n) when is_integer(n), do: n
  defp prio(_), do: 0

  defp rule(exprs) do
    Enum.reduce(exprs, %{matches: [], verdict: nil}, fn expr, acc ->
      case expr(expr) do
        :skip -> acc
        {:match, m} -> %{acc | matches: acc.matches ++ m}
        {:verdict, v} -> %{acc | verdict: v}
      end
    end)
  end

  defp expr(%{"match" => %{"op" => op, "left" => left, "right" => right}}) do
    op = if op == "!=", do: :ne, else: :eq

    case field(left) do
      {:unknown, _} = u -> {:match, [{u, :eq, []}]}
      {:dport, proto} -> {:match, proto_match(proto) ++ [{:dport, op, values(right)}]}
      f -> {:match, [{f, op, values(right)}]}
    end
  end

  defp expr(%{"accept" => _}), do: {:verdict, :accept}
  defp expr(%{"drop" => _}), do: {:verdict, :drop}
  defp expr(%{"reject" => _}), do: {:verdict, :reject}
  defp expr(%{"return" => _}), do: {:verdict, :return}
  defp expr(%{"jump" => %{"target" => t}}), do: {:verdict, {:jump, t}}
  defp expr(%{"goto" => %{"target" => t}}), do: {:verdict, {:goto, t}}

  defp expr(map) when is_map(map) do
    if map |> Map.keys() |> Enum.all?(&(&1 in @ignored)),
      do: :skip,
      else: {:match, [{{:unknown, Jason.encode!(map)}, :eq, []}]}
  end

  defp proto_match(nil), do: []
  defp proto_match(p), do: [{:l4proto, :eq, [{:str, p}]}]

  defp field(%{"meta" => %{"key" => k}}) when k in ["iifname", "iif"], do: :iifname
  defp field(%{"meta" => %{"key" => k}}) when k in ["oifname", "oif"], do: :oifname
  defp field(%{"meta" => %{"key" => "l4proto"}}), do: :l4proto
  defp field(%{"meta" => %{"key" => "mark"}}), do: :mark
  defp field(%{"ct" => %{"key" => "state"}}), do: :ct_state

  defp field(%{"payload" => %{"protocol" => p, "field" => "saddr"}}) when p in ["ip", "ip6"], do: :saddr

  defp field(%{"payload" => %{"protocol" => p, "field" => "daddr"}}) when p in ["ip", "ip6"], do: :daddr

  defp field(%{"payload" => %{"protocol" => "ip", "field" => "protocol"}}), do: :l4proto
  defp field(%{"payload" => %{"protocol" => "ip6", "field" => "nexthdr"}}), do: :l4proto

  defp field(%{"payload" => %{"protocol" => p, "field" => "dport"}}) when p in ["tcp", "udp"], do: {:dport, p}

  defp field(%{"payload" => %{"protocol" => "th", "field" => "dport"}}), do: {:dport, nil}

  defp field(%{"&" => [%{"meta" => %{"key" => "mark"}}, mask]}) when is_integer(mask), do: {:mark, mask}

  defp field(other), do: {:unknown, Jason.encode!(other)}

  defp values(%{"set" => elems}), do: Enum.map(elems, &value/1)
  defp values(list) when is_list(list), do: Enum.map(list, &value/1)
  defp values(v), do: [value(v)]

  defp value(%{"prefix" => %{"addr" => a, "len" => l}}), do: Ruleset.parse_net("#{a}/#{l}")
  defp value(%{"range" => [lo, hi]}) when is_integer(lo), do: {:range, lo, hi}
  defp value(%{"elem" => %{"val" => v}}), do: value(v)
  defp value(n) when is_integer(n), do: {:int, n}
  defp value("@" <> name), do: {:set_ref, name}

  defp value(s) when is_binary(s) do
    Ruleset.parse_net(s) || {:str, s}
  end

  defp value(other), do: {:str, Jason.encode!(other)}
end

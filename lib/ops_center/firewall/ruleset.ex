defmodule OpsCenter.Firewall.Ruleset do
  @moduledoc """
  A minimal model of an nftables ruleset and an evaluator for host-destined
  packets (the `input` hook).

  Both parsers (`OpsCenter.Firewall.NftText` for a rendered file,
  `OpsCenter.Firewall.NftJson` for `nft -j list ruleset`) produce this model:

      %{chains: %{{family, table, chain} => chain}, sets: %{{family, table, name} => [value]}}

  where a chain is `%{hook: "input" | nil, policy: "drop" | "accept" | nil,
  prio: integer, rules: [rule]}` and a rule is `%{matches: [match], verdict:
  verdict}`. A match is `{field, op, [value]}`; a field the model does not
  understand is `{:unknown, text}`, which makes any packet reaching that rule
  *indeterminate* rather than silently matched or skipped.

  Values: `{:str, s}` (a trailing `*` is a prefix wildcard), `{:int, n}`,
  `{:range, lo, hi}`, `{:net, addr_tuple, prefix_len}`, `{:set_ref, name}`.
  """

  import Bitwise

  @type packet :: %{
          iifname: String.t(),
          saddr: :inet.ip_address(),
          proto: String.t(),
          dport: non_neg_integer(),
          mark: non_neg_integer(),
          ct_state: String.t()
        }

  @doc """
  Decide `packet` through every base chain on the input hook, in priority
  order. Returns `:accept`, `:drop` or `{:indeterminate, reason}`.
  """
  @spec decide(map(), packet()) :: :accept | :drop | {:indeterminate, String.t()}
  def decide(%{chains: chains} = model, packet) do
    base =
      chains
      |> Enum.filter(fn {{family, _, _}, c} -> c.hook == "input" and family in ["inet", "ip"] end)
      |> Enum.sort_by(fn {_, c} -> c.prio end)

    if base == [] do
      {:indeterminate, "no input base chain"}
    else
      Enum.reduce_while(base, :accept, fn {key, chain}, _ ->
        case run_chain(model, key, chain, packet, 0) do
          :accept -> {:cont, :accept}
          :return -> {:cont, policy(chain)}
          other -> {:halt, other}
        end
      end)
    end
  end

  defp policy(%{policy: "drop"}), do: :drop
  defp policy(_), do: :accept

  defp run_chain(_model, _key, _chain, _packet, depth) when depth > 16, do: {:indeterminate, "jump depth exceeded"}

  defp run_chain(model, {fam, table, _} = key, chain, packet, depth) do
    chain.rules
    |> Enum.reduce_while(:fallthrough, fn rule, _ ->
      case match_rule(model, key, rule.matches, packet) do
        false ->
          {:cont, :fallthrough}

        {:indeterminate, _} = ind ->
          {:halt, ind}

        true ->
          case rule.verdict do
            nil ->
              {:cont, :fallthrough}

            :accept ->
              {:halt, :accept}

            v when v in [:drop, :reject] ->
              {:halt, :drop}

            :return ->
              {:halt, :return}

            {:unknown, text} ->
              {:halt, {:indeterminate, "unknown verdict #{text}"}}

            {kind, target} when kind in [:jump, :goto] ->
              case Map.fetch(model.chains, {fam, table, target}) do
                {:ok, sub} ->
                  case run_chain(model, {fam, table, target}, sub, packet, depth + 1) do
                    r when r in [:return, :fallthrough] and kind == :jump -> {:cont, :fallthrough}
                    r when r in [:return, :fallthrough] -> {:halt, :return}
                    r -> {:halt, r}
                  end

                :error ->
                  {:halt, {:indeterminate, "missing chain #{target}"}}
              end
          end
      end
    end)
    |> case do
      :fallthrough -> if chain.hook, do: policy(chain), else: :fallthrough
      other -> other
    end
  end

  # A rule matches when every match holds. Any false match ends it as
  # `false` (even past an unknown one: the rule cannot apply); otherwise an
  # unknown match makes it indeterminate.
  defp match_rule(model, key, matches, packet) do
    results = Enum.map(matches, &match_one(model, key, &1, packet))

    cond do
      false in results -> false
      ind = Enum.find(results, &match?({:indeterminate, _}, &1)) -> ind
      true -> true
    end
  end

  defp match_one(_m, _k, {{:unknown, text}, _, _}, _p), do: {:indeterminate, "unknown match: #{text}"}

  defp match_one(model, key, {field, op, values}, packet) do
    with {:ok, values} <- resolve(model, key, values) do
      hit = Enum.any?(values, &value_match?(field, &1, packet))

      case op do
        :eq -> hit
        :ne -> not hit
      end
    end
  end

  defp resolve(model, {fam, table, _}, values) do
    Enum.reduce_while(values, {:ok, []}, fn
      {:set_ref, name}, {:ok, acc} ->
        case Map.fetch(model.sets, {fam, table, name}) do
          {:ok, elems} -> {:cont, {:ok, acc ++ elems}}
          :error -> {:halt, {:indeterminate, "unknown set @#{name}"}}
        end

      v, {:ok, acc} ->
        {:cont, {:ok, acc ++ [v]}}
    end)
  end

  defp value_match?(:iifname, {:str, s}, %{iifname: name}), do: str_match?(s, name)
  defp value_match?(:saddr, {:net, net, len}, %{saddr: a}), do: in_net?(a, net, len)
  defp value_match?(:l4proto, {:str, s}, %{proto: p}), do: s == p
  defp value_match?(:dport, v, %{dport: port}), do: int_match?(v, port)
  defp value_match?(:ct_state, {:str, s}, %{ct_state: st}), do: s == st
  defp value_match?({:mark, mask}, {:int, v}, %{mark: m}), do: (m &&& mask) == v
  defp value_match?(:mark, {:int, v}, %{mark: m}), do: m == v
  # Output-interface and destination matches never hold on the input hook's
  # host-destined packets in this model (no oif; daddr is the host itself).
  defp value_match?(:oifname, _, _), do: false
  defp value_match?(:daddr, _, _), do: false
  defp value_match?(_, _, _), do: false

  defp str_match?(pattern, name) do
    if String.ends_with?(pattern, "*"),
      do: String.starts_with?(name, String.trim_trailing(pattern, "*")),
      else: pattern == name
  end

  defp int_match?({:int, n}, port), do: n == port
  defp int_match?({:range, lo, hi}, port), do: port >= lo and port <= hi
  defp int_match?(_, _), do: false

  @doc false
  def in_net?(addr, net, len) when tuple_size(addr) == tuple_size(net) do
    width = if tuple_size(addr) == 4, do: 32, else: 128
    shift = width - len
    to_int(addr) >>> shift == to_int(net) >>> shift
  end

  def in_net?(_, _, _), do: false

  defp to_int({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  defp to_int(t) when tuple_size(t) == 8, do: t |> Tuple.to_list() |> Enum.reduce(0, fn w, acc -> (acc <<< 16) + w end)

  @doc "Parse `a.b.c.d[/n]` (or IPv6) into `{:net, addr, len}`, or nil."
  @spec parse_net(String.t()) :: {:net, :inet.ip_address(), non_neg_integer()} | nil
  def parse_net(text) do
    {addr_s, len_s} =
      case String.split(text, "/") do
        [a] -> {a, nil}
        [a, l] -> {a, l}
        _ -> {"", nil}
      end

    case :inet.parse_strict_address(String.to_charlist(addr_s)) do
      {:ok, addr} ->
        width = if tuple_size(addr) == 4, do: 32, else: 128

        len =
          case len_s && Integer.parse(len_s) do
            nil -> width
            {n, ""} when n >= 0 and n <= width -> n
            _ -> nil
          end

        if len, do: {:net, addr, len}

      _ ->
        nil
    end
  end

  @doc "All destination ports any rule mentions, as `{proto | :any, port}` (ranges ≤ 64 expanded, else endpoints)."
  @spec mentioned_ports(map()) :: MapSet.t()
  def mentioned_ports(%{chains: chains, sets: sets}) do
    for {_, chain} <- chains,
        %{matches: matches} <- chain.rules,
        {:dport, _, values} <- matches,
        proto = rule_proto(matches),
        v <- Enum.flat_map(values, &expand_ref(&1, sets)),
        port <- ports_of(v),
        into: MapSet.new(),
        do: {proto, port}
  end

  defp rule_proto(matches) do
    Enum.find_value(matches, :any, fn
      {:l4proto, :eq, [{:str, p}]} -> p
      _ -> nil
    end)
  end

  defp expand_ref({:set_ref, _}, _sets), do: []
  defp expand_ref(v, _), do: [v]

  defp ports_of({:int, n}), do: [n]
  defp ports_of({:range, lo, hi}) when hi - lo <= 64, do: Enum.to_list(lo..hi)
  defp ports_of({:range, lo, hi}), do: [lo, hi]
  defp ports_of(_), do: []
end

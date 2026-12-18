defmodule OpsCenter.Firewall.NftText do
  @moduledoc """
  Parses a rendered nftables file (the subset the ruleset template uses) into
  the `OpsCenter.Firewall.Ruleset` model. Used for the offline render check,
  where the ruleset cannot be loaded into a kernel.

  Statements the parser does not understand become `{:unknown, text}`
  matches, so a packet that reaches them is indeterminate, never guessed.
  """

  alias OpsCenter.Firewall.Ruleset

  @doc "Parse rendered nft text into the ruleset model."
  @spec parse(String.t()) :: map()
  def parse(text) do
    text
    |> String.split("\n")
    |> Enum.map(&strip_comment/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce(%{model: %{chains: %{}, sets: %{}}, stack: []}, &line/2)
    |> Map.fetch!(:model)
  end

  # `#` starts a comment outside quotes.
  defp strip_comment(line) do
    {out, _} =
      line
      |> String.graphemes()
      |> Enum.reduce_while({"", false}, fn
        "\"", {acc, q} -> {:cont, {acc <> "\"", not q}}
        "#", {acc, false} -> {:halt, {acc, false}}
        c, {acc, q} -> {:cont, {acc <> c, q}}
      end)

    out
  end

  defp line("flush ruleset", st), do: st

  defp line(l, %{stack: []} = st) do
    case Regex.run(~r/\Atable\s+(\w+)\s+(\S+)\s*\{\z/, l) do
      [_, fam, name] -> %{st | stack: [{:table, fam, name}]}
      _ -> st
    end
  end

  defp line("}", %{stack: [_ | rest]} = st), do: %{st | stack: rest}

  defp line(l, %{stack: [{:table, fam, table} | _] = stack} = st) do
    cond do
      m = Regex.run(~r/\Achain\s+(\S+)\s*\{\z/, l) ->
        [_, name] = m
        key = {fam, table, name}
        chain = %{hook: nil, policy: nil, prio: 0, rules: []}
        %{st | model: put_in(st.model, [:chains, key], chain), stack: [{:chain, key} | stack]}

      m = Regex.run(~r/\Aset\s+(\S+)\s*\{\z/, l) ->
        [_, name] = m
        key = {fam, table, name}
        %{st | model: put_in(st.model, [:sets, key], []), stack: [{:set, key} | stack]}

      true ->
        st
    end
  end

  defp line(l, %{stack: [{:set, key} | _]} = st) do
    case Regex.run(~r/\Aelements\s*=\s*\{(.*)\}\z/, l) do
      [_, elems] ->
        values =
          elems |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.map(&value/1)

        %{st | model: update_in(st.model, [:sets, key], &(&1 ++ values))}

      _ ->
        st
    end
  end

  defp line(l, %{stack: [{:chain, key} | _]} = st) do
    if String.starts_with?(l, "type ") do
      hook = Regex.run(~r/\bhook\s+(\w+)/, l)
      prio = Regex.run(~r/\bpriority\s+(-?\d+)/, l)
      policy = Regex.run(~r/\bpolicy\s+(\w+)/, l)

      update = fn c ->
        %{
          c
          | hook: hook && Enum.at(hook, 1),
            prio: (prio && String.to_integer(Enum.at(prio, 1))) || 0,
            policy: policy && Enum.at(policy, 1)
        }
      end

      %{st | model: update_in(st.model, [:chains, key], update)}
    else
      rule = l |> String.trim_trailing(";") |> tokenize() |> rule([], nil)
      %{st | model: update_in(st.model, [:chains, key, :rules], &(&1 ++ [rule]))}
    end
  end

  defp line(_l, st), do: st

  # ── rule statements ───────────────────────────────────────────────────

  @doc false
  def tokenize(text) do
    ~r/"[^"]*"|\{|\}|,|!=|==|&|[^\s{},]+/
    |> Regex.scan(text)
    |> List.flatten()
  end

  defp rule([], matches, verdict), do: %{matches: Enum.reverse(matches), verdict: verdict}

  defp rule([kw, v | rest], m, vd) when kw in ["iif", "iifname"], do: with_value(:iifname, [v | rest], m, vd)

  defp rule([kw, v | rest], m, vd) when kw in ["oif", "oifname"], do: with_value(:oifname, [v | rest], m, vd)

  defp rule(["ip", "saddr" | rest], m, vd), do: with_value(:saddr, rest, m, vd)
  defp rule(["ip6", "saddr" | rest], m, vd), do: with_value(:saddr, rest, m, vd)
  defp rule(["ip", "daddr" | rest], m, vd), do: with_value(:daddr, rest, m, vd)
  defp rule(["ip6", "daddr" | rest], m, vd), do: with_value(:daddr, rest, m, vd)
  defp rule(["ip", "protocol" | rest], m, vd), do: with_value(:l4proto, rest, m, vd)
  defp rule(["ip6", "nexthdr" | rest], m, vd), do: with_value(:l4proto, rest, m, vd)
  defp rule(["meta", "l4proto" | rest], m, vd), do: with_value(:l4proto, rest, m, vd)
  defp rule(["ct", "state" | rest], m, vd), do: with_value(:ct_state, rest, m, vd)

  defp rule([proto, "dport" | rest], m, vd) when proto in ["tcp", "udp"],
    do: with_value(:dport, rest, [{:l4proto, :eq, [{:str, proto}]} | m], vd)

  defp rule(["th", "dport" | rest], m, vd), do: with_value(:dport, rest, m, vd)

  defp rule(["meta", "mark", "&", mask, "==", v | rest], m, vd),
    do: rule(rest, [{{:mark, int(mask)}, :eq, [{:int, int(v)}]} | m], vd)

  # Set-add/update statements (port knocking: `add @knock_1 { ip saddr }`) are
  # side effects on a dynamic set, not matches: skip them. The checker decides
  # a first packet from a source that has not knocked, so dynamic sets (declared
  # without `elements`) stay empty and gate nothing open.
  defp rule([op, "@" <> _, "{" | rest], m, vd) when op in ["add", "update"] do
    {_inner, ["}" | after_set]} = Enum.split_while(rest, &(&1 != "}"))
    rule(after_set, m, vd)
  end

  defp rule(["counter" | rest], m, vd), do: rule(rest, m, vd)
  defp rule(["log" | rest], m, vd), do: rule(skip_log_opts(rest), m, vd)
  defp rule(["comment", _ | rest], m, vd), do: rule(rest, m, vd)

  defp rule([v | rest], m, _vd) when v in ["accept", "drop", "reject", "return"],
    do: rule(skip_reject_opts(rest), m, verdict_atom(v))

  defp rule([v, target | rest], m, _vd) when v in ["jump", "goto"], do: rule(rest, m, {verdict_atom(v), target})

  # Anything else: the remainder of the rule is not understood.
  defp rule(tokens, m, _vd) do
    text = Enum.join(tokens, " ")
    %{matches: Enum.reverse([{{:unknown, text}, :eq, []} | m]), verdict: {:unknown, text}}
  end

  defp verdict_atom("accept"), do: :accept
  defp verdict_atom("drop"), do: :drop
  defp verdict_atom("reject"), do: :reject
  defp verdict_atom("return"), do: :return
  defp verdict_atom("jump"), do: :jump
  defp verdict_atom("goto"), do: :goto

  defp skip_log_opts([k, _ | rest]) when k in ["prefix", "level", "flags"], do: skip_log_opts(rest)

  defp skip_log_opts(rest), do: rest

  defp skip_reject_opts(["with" | rest]), do: Enum.drop(rest, 2)
  defp skip_reject_opts(rest), do: rest

  defp with_value(field, ["!=" | rest], m, vd), do: with_value(field, rest, m, vd, :ne)
  defp with_value(field, ["==" | rest], m, vd), do: with_value(field, rest, m, vd, :eq)
  defp with_value(field, rest, m, vd), do: with_value(field, rest, m, vd, :eq)

  defp with_value(field, ["{" | rest], m, vd, op) do
    {inner, ["}" | after_set]} = Enum.split_while(rest, &(&1 != "}"))
    values = inner |> Enum.reject(&(&1 == ",")) |> Enum.flat_map(&values_of(field, &1))
    rule(after_set, [{field, op, values} | m], vd)
  end

  defp with_value(field, [v | rest], m, vd, op), do: rule(rest, [{field, op, values_of(field, v)} | m], vd)

  defp values_of(:ct_state, v), do: v |> String.split(",") |> Enum.map(&{:str, &1})
  defp values_of(_field, v), do: [value(v)]

  @doc false
  def value("@" <> name), do: {:set_ref, name}
  def value("\"" <> _ = q), do: {:str, String.trim(q, "\"")}

  def value(v) do
    cond do
      Regex.match?(~r/\A\d+\z/, v) ->
        {:int, String.to_integer(v)}

      m = Regex.run(~r/\A(\d+)-(\d+)\z/, v) ->
        [_, lo, hi] = m
        {:range, String.to_integer(lo), String.to_integer(hi)}

      net = Ruleset.parse_net(v) ->
        net

      true ->
        {:str, v}
    end
  end

  defp int("0x" <> hex), do: String.to_integer(hex, 16)
  defp int(dec), do: String.to_integer(dec)
end

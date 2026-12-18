defmodule OpsCenter.Firewall.Check do
  @moduledoc """
  Checks an nftables ruleset against the declared flow matrix
  (`infrastructure/firewall/flow_matrix.json`).

  For every source zone and every destination `(protocol, port)` in the
  checked universe, a new packet from the zone to the host is decided through
  the input hook. The cell must agree with the matrix: accepted iff the port
  is in the zone's `allow` list. The universe is finite — the matrix's own
  ports, its `probe` list and every destination port any rule in the
  ruleset mentions — so the check is exhaustive over it, not sampled. A
  cell the evaluator cannot decide (an unknown expression on the path) is a
  failure too. The input hook's default policy must be the declared one.
  """

  alias OpsCenter.Firewall.Ruleset

  @type finding :: %{
          zone: String.t(),
          proto: String.t(),
          port: non_neg_integer(),
          expected: :accept | :drop,
          got: term()
        }

  @doc """
  Load the matrix JSON. A matrix may name a base with `"extends"` (a path
  relative to itself): its zones and allows replace the base's per zone, its
  probes are added. Used for scenario matrices (port knocking, the minimal
  host profile) that differ from the main matrix in a few cells.
  """
  @spec load_matrix(Path.t()) :: map()
  # sobelow_skip ["Traversal.FileModule"]
  # The path comes from the operator's command line or the repo default, never
  # from a request.
  def load_matrix(path) do
    matrix = path |> File.read!() |> Jason.decode!()

    case Map.pop(matrix, "extends") do
      {nil, m} ->
        m

      {base_path, m} ->
        base = load_matrix(Path.join(Path.dirname(path), base_path))

        base
        |> Map.merge(Map.drop(m, ["zones", "allow", "probe"]))
        |> Map.put("zones", Map.merge(base["zones"] || %{}, m["zones"] || %{}))
        |> Map.put("allow", Map.merge(base["allow"] || %{}, m["allow"] || %{}))
        |> Map.put("probe", Enum.uniq((base["probe"] || []) ++ (m["probe"] || [])))
    end
  end

  @doc """
  Run the check. `opts[:wan]` names the interface that stands for the
  matrix's `@wan` placeholder. Returns `{:ok, cells_checked}` or
  `{:error, findings}`.
  """
  @spec run(map(), map(), keyword()) :: {:ok, non_neg_integer()} | {:error, [finding() | map()]}
  def run(model, matrix, opts \\ []) do
    wan = Keyword.get(opts, :wan, "eth0")
    zones = zones(matrix, wan)
    universe = universe(model, matrix)

    policy_findings = policy_findings(model, matrix)

    cells =
      for {zone, packet_base} <- zones, {proto, port} <- universe do
        expected = if allowed?(matrix, zone, proto, port), do: :accept, else: :drop
        got = Ruleset.decide(model, Map.merge(packet_base, %{proto: proto, dport: port}))
        %{zone: zone, proto: proto, port: port, expected: expected, got: got}
      end

    case policy_findings ++ Enum.reject(cells, &(&1.got == &1.expected)) do
      [] -> {:ok, length(cells)}
      findings -> {:error, findings}
    end
  end

  @doc "Human-readable lines for findings."
  @spec format([map()]) :: [String.t()]
  def format(findings) do
    Enum.map(findings, fn
      %{zone: z, proto: p, port: n, expected: e, got: g} ->
        "#{z} -> host #{p}/#{n}: declared #{e}, ruleset #{inspect(g)}"

      %{policy: hook, expected: e, got: g} ->
        "input policy #{hook}: declared #{e}, ruleset #{inspect(g)}"
    end)
  end

  defp policy_findings(model, matrix) do
    expected = get_in(matrix, ["policy", "input"]) || "drop"

    model.chains
    |> Enum.filter(fn {{fam, _, _}, c} -> c.hook == "input" and fam in ["inet", "ip"] end)
    |> Enum.reject(fn {_, c} -> c.policy == expected end)
    |> Enum.map(fn {_, c} -> %{policy: "input", expected: expected, got: c.policy} end)
  end

  defp zones(matrix, wan) do
    for {name, z} <- matrix["zones"] do
      iif = if z["iifname"] == "@wan", do: wan, else: z["iifname"]
      {:net, saddr, _} = Ruleset.parse_net(z["saddr"])
      {name, %{iifname: iif, saddr: saddr, mark: z["mark"] || 0, ct_state: "new"}}
    end
  end

  defp universe(model, matrix) do
    declared =
      for {_, entries} <- matrix["allow"], is_list(entries), e <- entries, do: e

    from_matrix = Enum.flat_map(declared ++ (matrix["probe"] || []), &expand_entry/1)

    from_rules =
      model
      |> Ruleset.mentioned_ports()
      |> Enum.flat_map(fn
        {:any, port} -> [{"tcp", port}, {"udp", port}]
        {proto, port} when proto in ["tcp", "udp"] -> [{proto, port}]
        _ -> []
      end)

    (from_matrix ++ from_rules) |> Enum.uniq() |> Enum.sort()
  end

  defp allowed?(matrix, zone, proto, port) do
    case get_in(matrix, ["allow", zone]) do
      "*" -> true
      nil -> false
      entries -> Enum.any?(entries, &({proto, port} in expand_entry(&1)))
    end
  end

  @doc false
  def expand_entry(entry) do
    [proto, ports] = String.split(entry, "/")

    case String.split(ports, "-") do
      [p] -> [{proto, String.to_integer(p)}]
      [lo, hi] -> for n <- String.to_integer(lo)..String.to_integer(hi), do: {proto, n}
    end
  end
end

defmodule Mix.Tasks.Opscenter.FirewallCheck do
  @shortdoc "Check an nftables ruleset against the declared flow matrix"
  @moduledoc """
  Checks an nftables ruleset against the declared flow matrix.

  Usage:

      # Render every scenario in infrastructure/firewall/scenarios.json for the
      # example inventory and check each against its matrix (gate mode)
      mix opscenter.firewall_check --render [--scenario NAME]

      # Check a rendered file or a live `nft -j list ruleset` dump
      mix opscenter.firewall_check --ruleset FILE [--wan eth0]

  Options:

    * `--matrix PATH` — the flow matrix for `--ruleset` (default
      `infrastructure/firewall/flow_matrix.json`; scenarios name their own)
    * `--wan IFACE` — the interface standing for the matrix's `@wan` zone
      (default `eth0`; render mode uses the interface the render used)

  A `.json` ruleset is parsed as `nft -j` output, anything else as nft text.
  Exits non-zero on any disagreeing or undecidable cell.
  """

  use Mix.Task

  alias OpsCenter.Firewall.Check
  alias OpsCenter.Firewall.NftJson
  alias OpsCenter.Firewall.NftText

  @switches [
    render: :boolean,
    ruleset: :string,
    matrix: :string,
    wan: :string,
    scenario: :string
  ]

  @scenarios "infrastructure/firewall/scenarios.json"

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: @switches)

    cond do
      opts[:render] ->
        failed =
          for s <- scenarios(opts[:scenario]), reduce: 0 do
            acc ->
              {model, wan} = render(s)
              matrix = Check.load_matrix(Path.join("infrastructure/firewall", s["matrix"]))
              acc + report(s["name"], Check.run(model, matrix, wan: opts[:wan] || wan))
          end

        if failed > 0,
          do: Mix.raise("firewall check failed: #{failed} scenario(s) disagree with their flow matrix")

      path = opts[:ruleset] ->
        matrix = Check.load_matrix(opts[:matrix] || "infrastructure/firewall/flow_matrix.json")

        if report("ruleset", Check.run(parse_file(path), matrix, wan: opts[:wan] || "eth0")) > 0,
          do: Mix.raise("firewall check failed")

      true ->
        Mix.raise("pass --render or --ruleset FILE")
    end
  end

  # Each scenario renders one template for one example host with explicit test
  # vars (the example inventory itself leaves operator choices unset) and is
  # checked against its own matrix.
  defp scenarios(only) do
    all = @scenarios |> File.read!() |> Jason.decode!()
    picked = if only, do: Enum.filter(all, &(&1["name"] == only)), else: all
    if picked == [], do: Mix.raise("no firewall scenario #{inspect(only)}"), else: picked
  end

  defp report(name, {:ok, cells}) do
    Mix.shell().info("✓ #{name}: firewall matches the flow matrix (#{cells} cells checked)")
    0
  end

  defp report(name, {:error, findings}) do
    Mix.shell().error("✗ #{name}: #{length(findings)} cell(s) disagree with the flow matrix")
    Enum.each(Check.format(findings), fn line -> Mix.shell().error("  " <> line) end)
    1
  end

  defp parse_file(path) do
    text = File.read!(path)
    if String.ends_with?(path, ".json"), do: NftJson.parse(text), else: NftText.parse(text)
  end

  # Offline render against the example inventory: local connection, no fleet
  # host contacted, no vault needed (a stub password script satisfies the
  # project's ansible.cfg).
  defp render(scenario) do
    dir = Path.join(System.tmp_dir!(), "fwcheck-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    dest = Path.join(dir, "nftables.conf")
    vault = Path.join(dir, "no-vault.sh")
    File.write!(vault, "#!/bin/sh\necho unused\n")
    File.chmod!(vault, 0o700)

    try do
      {out, code} =
        System.cmd(
          "ansible-playbook",
          [
            "-i",
            "inventories/example/hosts.yml",
            "playbooks/render-nftables-offline.yml",
            "-e",
            "nft_render_host=#{scenario["host"]}",
            "-e",
            "nft_render_template=#{scenario["template"]}",
            "-e",
            "@#{Path.expand(Path.join("infrastructure/firewall", scenario["vars"]))}",
            "-e",
            "nft_render_dest=#{dest}"
          ],
          cd: "infrastructure",
          stderr_to_stdout: true,
          env: [{"ANSIBLE_VAULT_PASSWORD_FILE", vault}, {"ANSIBLE_NOCOLOR", "1"}]
        )

      if code != 0, do: Mix.raise("nftables render failed:\n#{out}")
      wan = dest |> Kernel.<>(".wan") |> File.read!() |> String.trim()
      {NftText.parse(File.read!(dest)), wan}
    after
      File.rm_rf(dir)
    end
  end
end

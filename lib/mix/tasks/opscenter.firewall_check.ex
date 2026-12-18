defmodule Mix.Tasks.Opscenter.FirewallCheck do
  @shortdoc "Check an nftables ruleset against the declared flow matrix"
  @moduledoc """
  Checks an nftables ruleset against the declared flow matrix.

  Usage:

      # Render the template for the example inventory and check it (gate mode)
      mix opscenter.firewall_check --render [--host server1]

      # Check a rendered file or a live `nft -j list ruleset` dump
      mix opscenter.firewall_check --ruleset FILE [--wan eth0]

  Options:

    * `--matrix PATH` — the flow matrix (default
      `infrastructure/firewall/flow_matrix.json`)
    * `--wan IFACE` — the interface standing for the matrix's `@wan` zone
      (default `eth0`; render mode uses the interface the render used)

  A `.json` ruleset is parsed as `nft -j` output, anything else as nft text.
  Exits non-zero on any disagreeing or undecidable cell.
  """

  use Mix.Task

  alias OpsCenter.Firewall.Check
  alias OpsCenter.Firewall.NftJson
  alias OpsCenter.Firewall.NftText

  @switches [render: :boolean, ruleset: :string, matrix: :string, wan: :string, host: :string]

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: @switches)
    matrix = Check.load_matrix(opts[:matrix] || "infrastructure/firewall/flow_matrix.json")

    {model, wan} =
      cond do
        opts[:render] -> render(opts[:host] || "server1")
        path = opts[:ruleset] -> {parse_file(path), opts[:wan] || "eth0"}
        true -> Mix.raise("pass --render or --ruleset FILE")
      end

    case Check.run(model, matrix, wan: opts[:wan] || wan) do
      {:ok, cells} ->
        Mix.shell().info("✓ firewall matches the flow matrix (#{cells} cells checked)")

      {:error, findings} ->
        Enum.each(Check.format(findings), fn line -> Mix.shell().error(line) end)

        Mix.raise("firewall check failed: #{length(findings)} cell(s) disagree with the flow matrix")
    end
  end

  defp parse_file(path) do
    text = File.read!(path)
    if String.ends_with?(path, ".json"), do: NftJson.parse(text), else: NftText.parse(text)
  end

  # Offline render against the example inventory: local connection, no fleet
  # host contacted, no vault needed (a stub password script satisfies the
  # project's ansible.cfg).
  defp render(host) do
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
            "nft_render_host=#{host}",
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

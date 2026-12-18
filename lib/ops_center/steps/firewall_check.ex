defmodule OpsCenter.Steps.FirewallCheck do
  @moduledoc """
  Quality gate step: `mix opscenter.firewall_check --render`.

  Renders the nftables template for the example inventory and checks the
  result against the declared flow matrix
  (`infrastructure/firewall/flow_matrix.json`), so a change that opens an
  undeclared flow — or closes a declared one — fails the gate. Skipped, not
  failed, where `ansible-playbook` is not installed; the skip is reported as
  such.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    if ansible_available?(opts) do
      Shell.run("mix", ["opscenter.firewall_check", "--render"], cd: opts[:cwd])
    else
      %{
        status: :skip,
        output: "ansible-playbook not installed — firewall render check skipped",
        error: nil
      }
    end
  end

  @doc false
  def ansible_available?(opts),
    do: Keyword.get_lazy(opts, :ansible?, fn -> System.find_executable("ansible-playbook") != nil end)
end

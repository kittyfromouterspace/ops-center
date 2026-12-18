defmodule OpsCenter.Agent.OperatorWriteToolsAuthzTest do
  @moduledoc """
  B-4837: `Policy.operator_write_mcp_tools/0` documents its members as
  admin-gated, but the list itself enforces nothing — each tool's resource
  action policy is the only gate. `mint_host_ssh_cert` drifted to
  `actor_present()` while its list comment still said "admin-gated".

  This test makes the classification authoritative: every operator write
  tool's action must refuse a plain `:user` actor (and a `:mission_user`).
  A "maybe" answer (a filter policy that could pass for some record) counts
  as allowed, so a resource cannot slip through on a row filter.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.User
  alias OpsCenter.Agent.Policy

  # Read-shaped members of the list: gated, but not writes.
  @reads [:get_env]

  defp tools_by_name do
    [OpsCenter.Domain, OpsCenter.Planning, OpsCenter.CostAllocation]
    |> Enum.flat_map(&AshAi.Info.tools/1)
    |> Map.new(&{&1.name, &1})
  end

  for role <- [:user, :mission_user] do
    test "every operator write MCP tool refuses a #{role} actor" do
      actor = %User{id: Ecto.UUID.generate(), platform_role: unquote(role), status: :active}
      tools = tools_by_name()

      allowed =
        for name <- Policy.operator_write_mcp_tools(),
            name not in @reads,
            tool = Map.fetch!(tools, name),
            Ash.can?({tool.resource, tool.action}, actor, maybe_is: true, run_queries?: false) do
          {name, tool.resource, tool.action}
        end

      assert allowed == [],
             "operator write tools reachable by a #{unquote(role)} actor: #{inspect(allowed)}"
    end
  end
end

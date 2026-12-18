defmodule OpsCenter.Maintenance.ManagedUnitRestartTest do
  @moduledoc """
  B-3220 — the agent gets a restart primitive for a DECLARED unit that is
  running but wedged. The fence lives on the ManagedService row, not in a
  hard-coded list: opt-in, mode, host and hourly cap are operator data.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Factory
  alias OpsCenter.Maintenance.Dispatcher

  setup do
    calls = :ets.new(:managed_restart_calls, [:public, :bag])

    Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, fn _node, module, fun, args, _timeout ->
      :ets.insert(calls, {module, fun, args})

      case {module, fun} do
        {Fusebox.Systemd, :allowed_services} ->
          ["pgbouncer", "meilisearch"]

        {Fusebox.Systemd, :action} ->
          if(:restart in args or :stop in args or :start in args, do: :ok, else: {:ok, :active})
      end
    end)

    on_exit(fn ->
      Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
    end)

    {:ok, calls: calls}
  end

  defp declare(attrs \\ %{}) do
    {:ok, _} =
      ManagedService.upsert_by_name(
        Map.merge(
          %{
            name: "pgbouncer.service",
            kind: :host_unit,
            hosts: ["server6"],
            criticality: :high,
            recovery: "restart pgbouncer",
            agent_restartable: true
          },
          attrs
        ),
        authorize?: false
      )
  end

  test "a declared, opted-in unit restarts and verifies", %{calls: calls} do
    declare()

    assert {:ok, outcome} = Dispatcher.restart_managed_unit("server6", "pgbouncer.service")
    assert outcome =~ "systemctl is-active confirms active"
    assert :ets.match(calls, {Fusebox.Systemd, :action, :_}) != []
  end

  test "a stop_start unit stops, starts, then verifies", %{calls: calls} do
    declare(%{name: "meilisearch.service", restart_mode: :stop_start})

    assert {:ok, _} = Dispatcher.restart_managed_unit("server6", "meilisearch.service")

    actions = calls |> :ets.match({Fusebox.Systemd, :action, :"$1"}) |> List.flatten()
    assert :stop in actions
    assert :start in actions
  end

  test "an undeclared unit is refused by name" do
    assert {:error, {:dispatch_refused, {:unit_not_declared, "server6", "systemd-resolved.service"}}} =
             Dispatcher.restart_managed_unit("server6", "systemd-resolved.service")
  end

  test "a declared but non-opted-in unit (patroni) is refused" do
    declare(%{name: "patroni.service", agent_restartable: false})

    assert {:error, {:dispatch_refused, {:agent_restart_refused, "patroni.service"}}} =
             Dispatcher.restart_managed_unit("server6", "patroni.service")
  end

  test "the per-row hourly cap is enforced against executed proposals" do
    declare(%{max_restarts_per_hour: 1})

    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Restart pgbouncer.",
          tool_name: "restart_managed_unit",
          tool_args: %{"server" => "server6", "unit" => "pgbouncer.service"}
        },
        admin
      )

    {:ok, _} =
      Ash.update(
        proposal,
        %{idempotency_key: "test:#{proposal.id}", outcome: "restarted"},
        action: :mark_executed,
        actor: admin,
        authorize?: false
      )

    assert {:error, {:dispatch_refused, {:restart_rate_exceeded, _, 1, 1}}} =
             Dispatcher.restart_managed_unit("server6", "pgbouncer.service")
  end
end

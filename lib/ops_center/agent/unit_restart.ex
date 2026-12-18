defmodule OpsCenter.Agent.UnitRestart do
  @moduledoc """
  B-2456: a `restart_host_unit` proposal approved by policy, outside the units
  whose restart a human still decides.

  The evidence (2026-09-18 → 11-02, 38 proposals, every one human-approved):
  18 executed; the 13 that failed were all `Maintenance.Dispatcher` refusing
  at the moment of action (`no_rung`, `unit_not_owed`, `plan_blocked`,
  `missing_server`) and changed nothing; of 7 rejections 3 were moot (the
  alert had resolved) and the one a human caught that would have hurt was a
  PgBouncer restart on the wrong host. So the human was protecting the
  database path, and the dispatcher was protecting everything else.

  An eligible proposal:

    * `tool_name` is `restart_host_unit`, with `server` and `unit` set;
    * the unit is NOT on `denylist/0`: the database path (pgbouncer,
      postgres, patroni, the replica proxy, etcd), the edge (haproxy), the
      host's control daemon (fusebox — if it does not come back the host is
      unmanaged) and access/network (ssh, wireguard, nftables, networkd).

  The Dispatcher's fences stay the safety net and are what make this safe:
  the plan is recomputed now; the unit must still be OWED by the host's
  `restart_units` step (a restart that is no longer needed is refused — the
  moot case); the host must advertise the unit; one host at a time under the
  fleet lease; the outcome is verified against systemd.

  `AutoApprove` honours `unit_restart: false` in `:agent_auto_approve`.

  **An incident restart is never eligible** (B-2556). A proposal with
  `reason: "incident"` restarts a unit `needrestart` does NOT owe, on the
  strength of a linked open situation or alert. The owner's decision
  (2026-11-07) is that a human approves every one, so `eligible?/2` is false
  for it and `AutoApprove.decision/2` refuses it before any other clause
  (`incident?/2`).
  """

  @denylist ~w(pgbouncer* pg-* postgres* patroni* etcd* haproxy* fusebox* ssh* openssh*
               wireguard* wg-quick* nftables* systemd-networkd* netplan*)

  @doc "Unit-name patterns (prefix `*`) that always stay with a human."
  def denylist, do: @denylist

  @doc "True for an eligible unit restart (pure, never raises)."
  @spec eligible?(String.t() | atom(), map() | nil) :: boolean()
  def eligible?(tool_name, %{} = args) do
    with "restart_host_unit" <- to_string(tool_name),
         false <- incident?(tool_name, args),
         server when is_binary(server) and server != "" <- arg(args, "server", :server),
         unit when is_binary(unit) and unit != "" <- arg(args, "unit", :unit) do
      not denied?(unit)
    else
      _ -> false
    end
  end

  def eligible?(_tool_name, _args), do: false

  @doc "True for a B-2556 incident restart: `restart_host_unit` with `reason: \"incident\"` (pure)."
  @spec incident?(String.t() | atom(), map() | nil) :: boolean()
  def incident?(tool_name, %{} = args) do
    to_string(tool_name) == "restart_host_unit" and
      to_string(arg(args, "reason", :reason)) == "incident"
  end

  def incident?(_tool_name, _args), do: false

  @doc false
  def denied?(unit) do
    name = unit |> String.trim() |> String.downcase()

    Enum.any?(@denylist, fn pattern ->
      if String.ends_with?(pattern, "*"),
        do: String.starts_with?(name, String.trim_trailing(pattern, "*")),
        else: name == pattern or name == pattern <> ".service"
    end)
  end

  defp arg(args, key, atom_key), do: Map.get(args, key) || Map.get(args, atom_key)
end

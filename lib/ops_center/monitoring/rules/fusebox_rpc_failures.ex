defmodule OpsCenter.Monitoring.Rules.FuseboxRpcFailures do
  @moduledoc """
  Cross-repo alert: Fusebox RPC call failure rate > 5%.

  Fires when the `:fusebox_rpc` SLI window for any scope
  `{function, project_slug}` shows a 30-minute burn rate > 6× (i.e.
  more than 6× the allowed error budget consumed). A persistent
  high RPC failure rate means the host daemon is overloaded, a
  function is timing out, or a Fusebox capability is degraded.

  ## Scope

  Per `{function, project_slug}` pair — each distinct RPC call path
  has its own alert so an overloaded `start_vm_for_version` doesn't
  mask a healthy `health_check_vm`.

  ## Runbook

  `infrastructure/runbooks/fusebox-rpc-failures.md`
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.SliWindow

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Control-plane transport."}

  @impl true
  def runbook_path, do: "fusebox-rpc-failures.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "B"

  @impl true
  def remediation_hint do
    "Check Fusebox logs on both servers for RPC timeouts. " <>
      "Verify wg0 connectivity between hosts. " <>
      "If a specific function is timing out, increase its primitive timeout in manifest §3.4."
  end

  # B-1063: this was `DateTime.add(DateTime.utc_now(), 30, :day)` — computed at
  # CALL time, so the shadow window receded 30 days on every evaluation and the
  # rule could never graduate. `shadow_until` must be a fixed instant, or it is
  # not a window at all. Pinned to a real one-week observed soak from the fix.
  @impl true
  def shadow_until, do: ~U[2026-09-10 00:00:00Z]

  @impl true
  def defer_when do
    [{:peer_recovery, threshold_multiplier: 2.0}]
  end

  @impl true
  def evaluate do
    scopes = SliWindow.all_scopes(:fusebox_rpc)

    scopes
    |> Enum.filter(fn {_scope, _good, total} -> total > 10 end)
    |> Enum.flat_map(fn {scope, _good, _total} ->
      case SliWindow.burn_rate(:fusebox_rpc, scope, 30) do
        {:ok, rate} when rate > 6.0 ->
          func_str = scope |> elem(0) |> to_string()
          proj_str = scope |> elem(1) |> to_string()

          [
            %Finding{
              rule_module: __MODULE__,
              scope_key: proj_str,
              severity: :warning,
              message: "Fusebox RPC burn rate #{Float.round(rate, 1)}× for #{func_str}/#{proj_str} (threshold: 6×)",
              metadata: %{
                "function" => func_str,
                "project_slug" => proj_str,
                "burn_rate" => rate
              }
            }
          ]

        _ ->
          []
      end
    end)
  end
end

defmodule OpsCenter.Monitoring.Rules.FuseboxHostHealth do
  @moduledoc """
  Cross-repo alert: Fusebox host resource pressure.

  Monitors the `:fusebox_host` SLI (disk_free_gb >= 10 = good) and
  fires when burn rate > 3× over the 2-hour window. This is a
  complementary alert to `DiskHigh` — DiskHigh pages at > 95% disk
  utilisation (emergency), while this rule notifies earlier when host
  resources are trending in the wrong direction.

  ## Scope

  Per server name.

  ## Runbook

  `infrastructure/runbooks/fusebox-host-health.md`
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.SliWindow

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :gap, action: nil, note: "Artifact GC / orphan cleanup action on the host."}

  @impl true
  def runbook_path, do: "fusebox-host-health.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  @impl true
  def remediation_hint do
    "Check fusebox host resources: free disk, memory, and VM count. " <>
      "Run artifact GC if disk is filling. " <>
      "If VM count is high, check for orphans with 'fusebox-ctl list --all'."
  end

  # B-1063: this was `DateTime.add(DateTime.utc_now(), 30, :day)` — computed at
  # CALL time, so the shadow window receded 30 days on every evaluation and the
  # rule could never graduate. `shadow_until` must be a fixed instant, or it is
  # not a window at all. Pinned to a real one-week observed soak from the fix.
  @impl true
  def shadow_until, do: ~U[2026-09-10 00:00:00Z]

  @impl true
  def evaluate do
    scopes = SliWindow.all_scopes(:fusebox_host)

    scopes
    |> Enum.filter(fn {_scope, _good, total} -> total > 5 end)
    |> Enum.flat_map(fn {scope, _good, _total} ->
      case SliWindow.burn_rate(:fusebox_host, scope, 120) do
        {:ok, rate} when rate > 3.0 ->
          [
            %Finding{
              rule_module: __MODULE__,
              scope_key: to_string(scope),
              severity: :warning,
              message: "Fusebox host resource burn rate #{Float.round(rate, 1)}× on #{scope} (threshold: 3×)",
              metadata: %{
                "server" => to_string(scope),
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

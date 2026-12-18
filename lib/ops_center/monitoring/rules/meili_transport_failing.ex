defmodule OpsCenter.Monitoring.Rules.MeiliTransportFailing do
  @moduledoc """
  The Meili build→serve transport cycle is failing as a whole on the build box
  (B-3510): quiesce, snapshot, start or a crash, before any per-host send runs.

  ## The hole this fills

  On 2026-12-06 example_app removed `ExampleApp.Search.MeiliQuiesce`, which fusebox
  calls over rpc before every snapshot. Every 2-minute cycle then ended
  `{:error, {:quiesce_failed, ... UndefinedFunctionError ...}}` and several hosts
  served a frozen corpus for ~46 h. Nothing alerted, because each neighbour
  rule is blind to this exact shape:

    * `MeiliShipFailing` reads per-host `send` results. No send ran.
    * `MeiliShipLag` compares serving received hwm against the builder's newest
      CUT. No snapshot was cut, so the two stayed equal: zero lag.
    * `MeiliActivationLag` measures received → adopted. Zero.
    * `MeiliServingStale` gated on "builder holds more docs". The same day's
      legacy-index deletes made the builder SMALLER, so it resolved (fixed in
      the same change: it now compares for any difference).

  ## Detection

  `MeiliReplication.last_cycle_failure/0`: one short status RPC to the build
  box. A last cycle that ended `{:error, _}` yields one finding (scope
  `"build"`). Quiet when transport is disabled, the box is unreachable, a cycle
  is running, or the last cycle succeeded — and a later successful cycle clears
  it, so one transient quiesce timeout is a blip, not a page.

  ## Debounce

  `notify_grace_seconds/0` holds notification for 30 min: a single quiesce can
  legitimately time out against a busy builder (its drain budget is 30 min), and
  the next cycle usually lands. A cycle that keeps failing past that is the
  outage this rule exists for.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Monitoring.Finding

  @grace_seconds 30 * 60

  @impl true
  def remediation,
    do: %{
      owner: :gap,
      action: nil,
      note:
        "A cycle failing before any send is usually a broken build-box precondition " <>
          "(the example_app quiesce rpc, a snapshot error); it needs a human to read the reason."
    }

  @impl true
  def runbook_path, do: "meili-auto-sync.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def notify_grace_seconds, do: @grace_seconds

  @impl true
  def remediation_hint do
    "The Meili transport cycle on the build box fails before it ships anything, so " <>
      "the serving hosts' corpus is frozen while the builder moves on. Read the reason in " <>
      "this alert and in `MeiliReplicationTick[transport]` logs (ops_center). " <>
      "`:quiesce_failed` means fusebox's rpc into example_app's `ExampleApp.Search.MeiliQuiesce` " <>
      "failed (missing module, timeout, node down); `:snapshot_failed` is a ZFS error on the " <>
      "build box's rpool/meili. Runbook: meili-auto-sync.md."
  end

  @impl true
  def evaluate, do: findings_for(MeiliReplication.last_cycle_failure(), DateTime.utc_now())

  @doc """
  Pure decision core (public for testing) over `last_cycle_failure/0`'s result.
  """
  @spec findings_for(:unknown | :ok | {:failed, term(), integer() | nil}, DateTime.t()) ::
          [Finding.t()]
  def findings_for({:failed, reason, started_at}, now) do
    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "build",
        severity: :warning,
        message:
          "Meili transport cycle on the build box failed before shipping: " <>
            "#{reason |> inspect() |> String.slice(0, 200)}#{since(started_at, now)} — " <>
            "server4/5 keep serving their last snapshot until a cycle succeeds",
        metadata: %{
          "reason" => reason |> inspect() |> String.slice(0, 1000),
          "cycle_started_at" => started_at
        }
      }
    ]
  end

  def findings_for(_ok_or_unknown, _now), do: []

  defp since(started_at, now) when is_integer(started_at) do
    mins = div(DateTime.to_unix(now) - started_at, 60)
    if mins >= 0, do: " (last cycle started #{mins} min ago)", else: ""
  end

  defp since(_, _), do: ""
end

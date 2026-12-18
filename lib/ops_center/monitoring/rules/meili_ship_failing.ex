defmodule OpsCenter.Monitoring.Rules.MeiliShipFailing do
  @moduledoc """
  A per-host `zfs send` in the Meili build→serve transport is failing (B-453).

  The transport cycle ships the freshly-built shard set to each serving host's
  recv-base with `send -i`. A send that fails to ONE host every cycle while the
  other shows `:ok` was previously buried in an `:info` log map — no alert, no
  retry counter. a compute host froze at a 4-day-old snapshot with zero signal
  (2026-07-02, combined with the blind monitoring of B-451). This rule makes that
  per-host divergence loud within minutes.

  ## Detection

  Reads the build box's last transport-cycle result
  (`MeiliReplication.last_ship_results/0` → one short RPC). A host whose last
  `send` result was anything but `:ok` yields a finding. The monitoring engine's
  own consecutive-failure tracking debounces it: a single transient send failure
  raises one finding that clears on the next successful cycle, while a host that
  fails every cycle climbs to the notify threshold within minutes — the "within
  minutes, not days" bar. Quiet (`[]`) when transport is disabled, the build box
  is unreachable, or no cycle has run (`:unknown`) — it never fires blind.

  This is the DIRECT send-failure signal; `MeiliServingStale` (8h adopted-hwm
  age) is the slower downstream proxy for the same freeze. A builder-wide
  quiesce/snapshot failure (no per-host send ran) is out of scope here — it is
  `MeiliTransportFailing` (B-3510), which exists because the "staleness paths"
  this note used to point at missed a 46 h quiesce outage.

  ## Scope

  Per serving host (`scope_key` = server name). Notify tier — a frozen serving
  corpus degrades search freshness, it is not a hard outage. Ships in shadow
  until graduated.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :gap, action: nil, note: "A persistent zfs send failure needs a fenced full re-seed action."}

  @impl true
  def runbook_path, do: "meili-auto-sync.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-07-18 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A per-host `zfs send` in the Meili transport is failing — that host's served " <>
      "corpus is frozen at its last good snapshot while the builder advances. Read the exact " <>
      "send error from `meili_transport_status` on the build box (server6 fusebox) and the " <>
      "`MeiliReplicationTick[transport]` logs on ops_center. If the incremental chain broke " <>
      "(the host's `from` base was GC'd off the build box → every `send -i` fails on the send " <>
      "side), reseed that host via `Fusebox.ControlPlane.reset_meili_replica/1` + a full send. " <>
      "Runbook: meili-auto-sync.md."
  end

  @impl true
  def evaluate do
    case MeiliReplication.last_ship_results() do
      results when is_list(results) -> findings_for(results)
      _unknown -> []
    end
  end

  @doc """
  Pure decision core (public for testing): one finding per host whose last ship
  failed.
  """
  @spec findings_for([%{server: String.t(), ok?: boolean(), error: term() | nil}]) :: [
          Finding.t()
        ]
  def findings_for(results) do
    for %{ok?: false} = r <- results do
      %Finding{
        rule_module: __MODULE__,
        scope_key: r.server,
        severity: :warning,
        message:
          "Meili transport send to #{r.server} failed: #{r.error |> inspect() |> String.slice(0, 160)} — " <>
            "its served shard set is frozen at the last good snapshot while the builder advances",
        metadata: %{
          "server" => r.server,
          "error" => inspect(r.error)
        }
      }
    end
  end
end

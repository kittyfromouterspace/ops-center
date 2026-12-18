defmodule OpsCenter.Monitoring.Rules.FuseboxPeerUnreachable do
  @moduledoc """
  Alert 4 from the proposal: **Fusebox peer unreachable ≥2 min.**

  One server cannot deploy or heartbeat because the mgmt VXLAN is down
  or the Fusebox node itself is dead. This blocks all deploys and
  heartbeat ingestion for that server's projects.

  ## Why this is page-worthy after sustained window

  A transient peer flap (reboot, network hiccup) self-heals within
  ~30-60s. A sustained unreachable (>2 min) means the host is genuinely
  sick or the cluster overlay is torn.

  ## Detection

  `PeerHealth.snapshot()` shows `:unreachable` for a server and its
  `unreachable_since` — the first tick of the CURRENT bad run — is more than
  2 minutes ago, i.e. the status has persisted across multiple probe ticks.

  ## B-1063: why this read `checked_at` and could never fire

  The original implementation tested `checked_at`, on the reading that "a
  `checked_at` older than 2 minutes means the status persisted". It does not:
  `checked_at` is stamped `DateTime.utc_now()` on EVERY probe whatever the
  outcome, and the probe runs every 30s. So the condition was only ever
  satisfiable when the probe itself had stopped running — this page-tier rule
  was structurally incapable of firing on an actually-unreachable peer, and
  did not, through the 2026-09-03 a compute host wedge (3.5h half-dead host, zero
  pages). `PeerHealth.Status.unreachable_since` is the fact this rule needs:
  sticky from the first bad probe, cleared the moment the peer answers.

  ## Scope

  Per-server. `scope_key` is the server name.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.PeerHealth
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Host or mesh down: console access."}

  # Two full probe intervals (30s each) + grace
  @unreachable_threshold_seconds 120

  @impl true
  def runbook_path, do: "fusebox-peer-unreachable.md"

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Restore mgmt VXLAN / Fusebox on the affected server. Check systemd-networkd for br-mgmt/vx-mgmt. " <>
      "If the host is down, check the hosting provider console access."
  end

  @impl true
  def defer_when do
    [
      {:peer_recovery, threshold_multiplier: 1.5}
    ]
  end

  @impl true
  def evaluate do
    multiplier = OpsCenter.Monitoring.defer_multiplier(__MODULE__, nil)

    PeerHealth.snapshot()
    |> Enum.filter(fn {_server, status} -> unreachable?(status, multiplier) end)
    |> Enum.map(fn {server, status} ->
      %Finding{
        rule_module: __MODULE__,
        scope_key: server,
        severity: :critical,
        message: "Fusebox peer #{server} unreachable for #{unreachable_duration(status)}s",
        metadata: %{
          "server" => server,
          "node" => status.node,
          "error" => status.error,
          "checked_at" => status.checked_at && DateTime.to_iso8601(status.checked_at),
          "unreachable_since" => status.unreachable_since && DateTime.to_iso8601(status.unreachable_since)
        }
      }
    end)
  rescue
    _ ->
      []
  end

  defp unreachable?(%{status: :unreachable, unreachable_since: %DateTime{} = since}, multiplier) do
    threshold = trunc(@unreachable_threshold_seconds * multiplier)
    DateTime.diff(DateTime.utc_now(), since, :second) > threshold
  end

  defp unreachable?(_, _), do: false

  defp unreachable_duration(%{unreachable_since: %DateTime{} = since}) do
    DateTime.diff(DateTime.utc_now(), since, :second)
  end

  defp unreachable_duration(_), do: "unknown"
end

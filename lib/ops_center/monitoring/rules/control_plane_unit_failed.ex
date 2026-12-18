defmodule OpsCenter.Monitoring.Rules.ControlPlaneUnitFailed do
  @moduledoc """
  B-698: a **host** systemd unit is failed or stopped.

  ## The gap this closes

  ops_center models projects and replicas — never the host services that carry
  them. On 2026-07-16 a build host's `haproxy.service` exited `226/NAMESPACE`, burned
  its five-restart budget in under a second, tripped the systemd start limit and
  stayed `failed` for a **week**. Every VM on that host silently lost its
  control-plane path — the `ops_center_tls` `:443` hairpin the VMs reach through
  an `/etc/hosts` pin lives in that proxy — so `OpsCenter.Runtime.Secrets.bootstrap!()`
  got `:econnrefused` and the apps sat in a heart crash-loop. Nothing alerted.

  Three things masked it, and each is a reason this rule reads the way it does:

    * `HAProxyDown` keys off the **external** public-endpoint prober, so it is
      structurally blind to a build host — those serve no public domain.
    * An orphaned `pg-replica-proxy.service` was still holding `:6433`, so every
      DB-reachability probe from inside the VMs passed while `:443` was gone.
      Port-level "can the VM reach the host" checks are not enough; the unit's
      own state is the truth.
    * The fusebox host pump reported `health: ok` throughout — that is kernel
      liveness, not service liveness.

  ## Signal

  The B-434 `host_facts` feed, extended by `Fusebox.HostFacts.collect/0` to post
  a `services` section. `HostFact.failed_units` is the ingest-derived union of

    * every unit systemd currently reports as **failed**, and
    * any **watched** control-plane unit that is loaded but not `active` — a unit
      that was stopped or masked reads `inactive`, not `failed`, and is just as
      much an outage.

  A unit absent from a host class (`LoadState=not-found`) is dropped at collection,
  so a build host is never accused of lacking a compute-only unit.

  Only fresh rows count, so a host that stopped posting cannot pin a stale alert
  (the B-147 frozen-table lesson). A host that stops posting entirely is
  `HostFactsStale`/`FuseboxHostHealth` territory, not this rule's.

  ## Tier

  `:notify`, scoped per server. Page tier belongs to the user-visible symptom
  (`HAProxyDown`, `AllReplicasDown`); this is the upstream cause, and its value is
  being loud early rather than waking someone at 3am. Ships in `:shadow` briefly
  to confirm the brand-new `services` feed is quiet on a healthy fleet — the
  fleet was verified all-green when this landed.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :converger, action: nil, note: "Convergers.ManagedUnit / PatroniMember restart the unit."}

  # The pump posts every 60s; ignore rows older than this.
  @stale_threshold_seconds 300

  # Losing these cuts VMs off the control plane or the database path, so they are
  # worth a louder severity than an arbitrary failed unit.
  @critical_units ~w(haproxy.service fusebox.service pgbouncer.service patroni.service)

  @meili_unit "meilisearch.service"

  @impl true
  def runbook_path, do: "control-plane-unit-failed.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # Give the new `services` feed a week to prove it is quiet on a healthy fleet
  # before it notifies.
  @impl true
  def shadow_until, do: ~U[2026-07-30 00:00:00Z]

  @impl true
  def remediation_hint do
    "A host systemd unit is failed or stopped. `systemctl status <unit>` on the host. " <>
      "For haproxy: the config validates independently (`haproxy -c -f /etc/haproxy/haproxy.cfg`), " <>
      "so check the unit's own failure — a `226/NAMESPACE` style transient used to become " <>
      "permanent via the start limit (fixed in B-698: StartLimitIntervalSec=0 + RestartSec=5s). " <>
      "Recover with `systemctl reset-failed <unit> && systemctl start <unit>`. On a Firecracker " <>
      "host also confirm the control-plane hairpin is back: the ops_center_tls frontend must be " <>
      "listening on the fc-bridge IP :443, since every VM reaches ops_center through it."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, rows} ->
        rows = Enum.filter(rows, &fresh?/1)

        # Only pay the HAProxy RPCs when some host reports Meili down.
        gated =
          if Enum.any?(rows, &(@meili_unit in (&1.failed_units || []))),
            do: MeiliReplication.gated_out_hosts(),
            else: MapSet.new()

        Enum.flat_map(rows, &(&1 |> drop_gated_meili(gated) |> finding_for()))

      _ ->
        []
    end
  end

  @doc """
  A stopped `meilisearch.service` on a host whose `meili-local` is in HAProxy
  maintenance is a planned roll or re-seed, not a failed unit: drop it from the
  row's failed units. `ManagedServiceDown` reports it once, as info. Public for tests.
  """
  def drop_gated_meili(hf, gated) do
    if MapSet.member?(gated, Map.get(hf, :server_name)),
      do: Map.update(hf, :failed_units, [], &List.delete(&1 || [], @meili_unit)),
      else: hf
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_threshold_seconds

  defp fresh?(_), do: false

  @doc """
  Pure per-host decision core: given a host-facts row (or a map with the same
  keys), return a finding when it reports any failed/stopped unit. `evaluate/0`
  is the DB-reading + freshness-filtering shell around this. Public for testing.
  """
  def finding_for(hf) do
    units = Map.get(hf, :failed_units) || []
    # B-698 box 3: `false` means the probe RAN and the hairpin did not answer.
    # `nil` is unknown (host reports no probe) and must stay quiet.
    edge_down? = Map.get(hf, :edge_healthy) == false

    if units == [] and not edge_down? do
      []
    else
      critical = Enum.filter(units, &(&1 in @critical_units))
      severity = if critical == [] and not edge_down?, do: :warning, else: :critical

      [
        %Finding{
          rule_module: __MODULE__,
          scope_key: Map.get(hf, :server_name),
          severity: severity,
          message: message(hf, units, critical, edge_down?),
          metadata: %{
            "server_name" => Map.get(hf, :server_name),
            "failed_units" => units,
            "critical_units" => critical,
            "edge_healthy" => Map.get(hf, :edge_healthy),
            "control_plane_edge" => Map.get(hf, :control_plane_edge, %{}),
            "unit_states" => hf |> Map.get(:services, %{}) |> Map.get("units", %{})
          }
        }
      ]
    end
  end

  # The hairpin being down is the most actionable thing we can say — every VM on
  # the host has lost its control-plane path — so it leads the message.
  defp message(hf, units, _critical, true) do
    "CONTROL-PLANE HAIRPIN DOWN on #{Map.get(hf, :server_name)}: the ops_center " <>
      "edge on #{edge_target(hf)} did not answer — every VM on this host has lost " <>
      "its path to OpsCenter" <> units_suffix(units)
  end

  defp message(hf, units, [], false) do
    "Host unit(s) failed or stopped on #{Map.get(hf, :server_name)}: #{Enum.join(units, ", ")}"
  end

  defp message(hf, units, critical, false) do
    "CONTROL-PLANE unit(s) down on #{Map.get(hf, :server_name)}: #{Enum.join(critical, ", ")}" <>
      other_units_suffix(units, critical)
  end

  defp edge_target(hf) do
    edge = Map.get(hf, :control_plane_edge) || %{}
    "#{Map.get(edge, "ip", "the fc-bridge IP")}:#{Map.get(edge, "port", 443)}"
  end

  defp units_suffix([]), do: ""
  defp units_suffix(units), do: " (failed units: #{Enum.join(units, ", ")})"

  defp other_units_suffix(units, critical) do
    case units -- critical do
      [] -> ""
      rest -> " (also: #{Enum.join(rest, ", ")})"
    end
  end
end

defmodule OpsCenter.Monitoring.Rules.AppProbeStale do
  @moduledoc """
  B-1550 follow-up: the host-side app prober itself has gone quiet.

  Fusebox's `AppLivenessProbe` asks every local VM's app for `/health` over the
  fc-bridge and the pump carries the reading on each heartbeat, stamping
  `ReplicaState.app_probe_at`. The pump OMITS the field once a reading is too
  old, so a dead or wedged prober shows up as an `app_probe_at` that stops
  advancing while the pump heartbeat (`last_heartbeat_at`) stays fresh.

  That is exactly what B-1550 was, undetected for up to six weeks: four worker
  placements' readings were dropped (a refused port retried past the probe's
  task timeout and lost its name), and `app_probe_at` froze at 2026-08-21 /
  09-14..15 while every other signal looked fine. Since the fix a refused port
  reads `unreachable` and still stamps the clock, so a frozen clock now means
  the prober — not the app — is broken.

  One finding per HOST (a prober is per host), listing the replicas whose
  reading is older than `@stale_after_s` although the host is heartbeating and
  the replica has an IP. A replica that has never had a reading (nil) is not
  counted: that is an older fusebox or a disabled prober, already the documented
  "no attestation" state.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  @stale_after_s 3600
  @pump_fresh_s 300

  @impl true
  def remediation,
    do: %{
      owner: :gap,
      action: nil,
      note: "Inspect Fusebox.AppLivenessProbe on the host (fusebox rpc); a restart of fusebox restarts it."
    }

  @impl true
  def runbook_path, do: "convergence-stuck.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "The host-side app prober has stopped producing readings for these replicas while the " <>
      "host itself is heartbeating. On the host: `fusebox rpc 'IO.inspect(:ets.tab2list(" <>
      ":fusebox_app_liveness))'` and `Fusebox.AppLivenessProbe.probe_now()` — an empty table " <>
      "with live targets is a wedged prober (restart fusebox; VMs survive). The B-982 veto " <>
      "lapses while it is stale, so app-dead recreates are no longer cross-checked."
  end

  @impl true
  def evaluate do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, servers} <- safe_read(Server) do
      names = Map.new(servers, &{&1.id, &1.name})
      findings(replicas, names, DateTime.utc_now())
    else
      _ -> []
    end
  end

  @doc "Pure: one finding per host whose prober readings have stalled."
  @spec findings([map()], %{optional(term()) => String.t()}, DateTime.t()) :: [Finding.t()]
  def findings(replicas, server_names, now) do
    replicas
    |> Enum.filter(&stalled?(&1, now))
    |> Enum.group_by(&Map.get(server_names, &1.server_id, "unknown"))
    |> Enum.map(fn {server, stalled} ->
      oldest = stalled |> Enum.map(& &1.app_probe_at) |> Enum.min(DateTime)
      vms = stalled |> Enum.map(&(&1.vm_name || &1.placement_name)) |> Enum.sort()

      %Finding{
        rule_module: __MODULE__,
        scope_key: "app-probe/#{server}",
        severity: :warning,
        message:
          "#{server}: app prober has produced no reading for #{length(stalled)} replica(s) " <>
            "(#{Enum.join(vms, ", ")}) — oldest #{div(DateTime.diff(now, oldest), 3600)}h ago — " <>
            "while the host heartbeats. A frozen probe clock reads as silence (B-1550).",
        metadata: %{
          "server" => server,
          "vm_names" => vms,
          "oldest_app_probe_at" => DateTime.to_iso8601(oldest)
        }
      }
    end)
  end

  defp stalled?(r, now) do
    is_binary(r.observed_ip) and r.observed_ip != "" and
      fresh?(r.last_heartbeat_at, now, @pump_fresh_s) and
      match?(%DateTime{}, r.app_probe_at) and
      not fresh?(r.app_probe_at, now, @stale_after_s)
  end

  defp fresh?(%DateTime{} = at, now, within_s), do: DateTime.diff(now, at) < within_s
  defp fresh?(_, _, _), do: false
end

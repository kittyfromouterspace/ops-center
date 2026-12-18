defmodule OpsCenter.Monitoring.Rules.HAProxyStale do
  @moduledoc """
  B-028: **HAProxy backend config is stale — the swap gate is stuck.**

  Detected when a phased swap is stuck in the `:swap_wait_haproxy` phase
  for more than 60 seconds. Either the `Fusebox.ControlPlane.haproxy_converge`
  RPC is consistently failing, or (B-977) it is returning `:ok` while the target
  host's live HAProxy is not serving the new VM's address. Either way HAProxy
  does not point at the new VM, and the swap cannot proceed to drain/reap the
  old one.

  **This alert firing is the gate working.** The old VM is still in rotation.
  The dangerous state is the inverse — the gate passing on a converge that never
  landed, which released `swap_reap_old` onto the only live ops_center backend
  on 2026-08-07. B-977 turned that silent failure into this alert.

  ## Why a separate rule from ConvergenceStuck

  ConvergenceStuck fires at 10 minutes for any stuck swap phase.
  HAProxyStale fires at 60 seconds specifically for `:swap_wait_haproxy`,
  giving the operator earlier visibility into HAProxy convergence failures
  before they become critical. The runbook is also different — HAProxyStale
  points at the Fusebox-side `haproxy_converge` endpoint, not at general
  swap lifecycle issues.

  ## Detection

  Every evaluate tick: read open (ended_at IS NULL) SwapAttempt rows
  where phase == :swap_wait_haproxy AND last_phase_at is >60s old.
  Fire one warning-level finding per stuck attempt.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "Swap HAProxy verify (B-977) + HAProxyDeriver re-converge the edge."}

  @stuck_threshold_seconds 60

  @impl true
  def runbook_path, do: "haproxy-stale.md"

  @impl true
  def slo_id, do: "C"

  @impl true
  def remediation_hint do
    "swap_wait_haproxy phase is stuck — the haproxy_converge RPC is failing, or (B-977) it " <>
      "succeeded but this host's HAProxy is not serving the new VM's address. Grep the reconciler " <>
      "log for `swap_haproxy_converge UNVERIFIED` — its `reason=` names which. Read HAProxy truth " <>
      "with `show servers state be_<slug>` on the runtime socket, NOT haproxy.cfg (routinely " <>
      "stale on this fleet). The old VM is still serving; the reconciler retries every tick."
  end

  @impl true
  def evaluate do
    with {:ok, stuck_attempts} <-
           safe_read(
             Ash.Query.filter(
               SwapAttempt,
               is_nil(ended_at) and phase == :swap_wait_haproxy
             )
           ),
         {:ok, projects} <- safe_read(Project),
         {:ok, intents} <- safe_read(ProjectIntent),
         {:ok, servers} <- safe_read(Server) do
      project_by_id = Map.new(projects, &{&1.id, &1})
      intent_by_project = Map.new(intents, &{&1.project_id, &1})
      server_by_id = Map.new(servers, &{&1.id, &1})

      stuck_attempts
      |> Enum.reject(fn attempt ->
        intent = Map.get(intent_by_project, attempt.project_id)
        intent && intent.paused
      end)
      |> Enum.filter(fn attempt ->
        stuck?(attempt)
      end)
      |> Enum.map(fn attempt ->
        build_finding(attempt, project_by_id, server_by_id)
      end)
    else
      _ -> []
    end
  end

  defp stuck?(%{last_phase_at: nil}), do: true

  defp stuck?(%{last_phase_at: %DateTime{} = ts}) do
    DateTime.diff(DateTime.utc_now(), ts, :second) > @stuck_threshold_seconds
  end

  defp build_finding(attempt, project_by_id, server_by_id) do
    project = Map.get(project_by_id, attempt.project_id)
    server = Map.get(server_by_id, attempt.server_id)
    project_slug = (project && project.slug) || attempt.project_id
    server_name = (server && server.name) || attempt.server_id

    %Finding{
      rule_module: __MODULE__,
      scope_key: project_slug,
      severity: :warning,
      message:
        "HAProxy stale for #{project_slug}/#{server_name}: swap_wait_haproxy stuck for >#{@stuck_threshold_seconds}s",
      metadata: %{
        "project_slug" => project_slug,
        "server_name" => server_name,
        "project_id" => attempt.project_id,
        "server_id" => attempt.server_id,
        "phase" => "swap_wait_haproxy",
        "last_phase_at" => attempt.last_phase_at && DateTime.to_iso8601(attempt.last_phase_at),
        "target_version" => attempt.target_version,
        "error" => attempt.error,
        "started_at" => attempt.started_at && DateTime.to_iso8601(attempt.started_at)
      }
    }
  end
end

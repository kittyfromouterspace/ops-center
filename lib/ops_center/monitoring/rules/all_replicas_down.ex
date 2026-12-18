defmodule OpsCenter.Monitoring.Rules.AllReplicasDown do
  @moduledoc """
  Alert 1 from the proposal: **Every replica of a project is unhealthy.**

  ## Why this is the only user-visible page

  DNS round-robins to both servers. One replica down = users see no
  error (the other server's HAProxy serves them). All replicas down =
  every request 502s. The rule is strictly symptom-based: we do NOT
  page on single-replica drift (that's drift, surfaced on /drift,
  reconciler converges within ~30s). We DO page when no replica can
  serve the user.

  Today (exampleapp, 2026-05-03) this exact condition lasted 3+ hours
  before manual triage. With this rule it's a phone buzz at minute 2.

  ## Detection

  For every `ProjectIntent` (paused projects skipped):
    - Look at `ReplicaState` for every server in `replica_servers`
    - If ALL replicas have `health` in `[:down, :missing, :unknown]`
      AND the most-recent heartbeat across them is older than 2 minutes
    - … fire one finding scoped to the project slug

  The 2-minute floor (vs the 30s heartbeat cadence) is deliberate:
  catches a real outage, doesn't catch a single missed tick.

  ## Scope

  Per-project. `scope_key` is the project slug — the dedupe key, so a
  project oscillating in/out doesn't double-page, but two different
  projects each going down get distinct alerts.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.BurnRate
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :converger, action: nil, note: "The reconciler recreates app-dead VMs."}

  # Catches outage, ignores missed-heartbeat noise.
  @stale_heartbeat_seconds 120
  @unhealthy_health_values [:down, :missing, :unknown]

  @impl true
  def runbook_path, do: "all-replicas-down.md"

  @impl true
  def slo_id, do: "B"

  @impl true
  def remediation_hint do
    "All replicas unhealthy — check if VMs crashed or heartbeats stopped. " <>
      "Look at /drift for the project; if swap_phase is non-idle, the swap may be stuck."
  end

  @impl true
  def evaluate do
    with {:ok, intents} <- safe_read(ProjectIntent),
         {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, servers} <- safe_read(Server),
         {:ok, projects} <- safe_read(Project) do
      project_by_id = Map.new(projects, &{&1.id, &1})
      server_by_name = Map.new(servers, &{&1.name, &1})
      replica_by_key = Map.new(replicas, &{{&1.project_id, &1.server_id}, &1})

      intents
      |> Enum.reject(&intent_skipped?/1)
      |> Enum.flat_map(fn intent ->
        evaluate_intent(intent, project_by_id, server_by_name, replica_by_key)
      end)
    else
      _ -> []
    end
  end

  defp evaluate_intent(intent, project_by_id, server_by_name, replica_by_key) do
    project = Map.get(project_by_id, intent.project_id)
    slug = project && project.slug

    server_names = intent.replica_servers || []

    if slug == nil or server_names == [] do
      []
    else
      replicas_for_intent =
        Enum.map(server_names, fn name ->
          case Map.get(server_by_name, name) do
            nil -> {name, nil}
            server -> {name, Map.get(replica_by_key, {intent.project_id, server.id})}
          end
        end)

      if all_unhealthy?(replicas_for_intent) do
        [build_finding(slug, replicas_for_intent)]
      else
        []
      end
    end
  end

  defp all_unhealthy?(replicas_for_intent) do
    Enum.all?(replicas_for_intent, fn {_name, replica} -> replica_unhealthy?(replica) end)
  end

  defp replica_unhealthy?(nil), do: true
  defp replica_unhealthy?(%{health: h}) when h in @unhealthy_health_values, do: true

  defp replica_unhealthy?(%{health: _, last_heartbeat_at: %DateTime{} = ts}) do
    # health=:ok but stale heartbeat = the row is lying (we saw this on
    # 2026-05-03 — exampleapp's stale row reported observed_version + ok
    # for hours after the VMs died).
    DateTime.diff(DateTime.utc_now(), ts, :second) > @stale_heartbeat_seconds
  end

  defp replica_unhealthy?(_), do: true

  defp build_finding(slug, replicas_for_intent) do
    summary =
      Enum.map_join(replicas_for_intent, " ", fn
        {name, nil} -> "#{name}=missing"
        {name, %{health: h}} -> "#{name}=#{h}"
      end)

    # Augment with burn-rate context (proposal §8.3): all-replicas-down
    # corresponds to SLI B (replica health) at 14.4× burn.
    burn_context =
      case BurnRate.evaluate(:health_check, slug, :page) do
        {:burning, rate, ctx} ->
          %{
            "burn_rate" => rate,
            "short_window_rate" => ctx.short_rate,
            "long_window_rate" => ctx.long_rate
          }

        :ok ->
          %{}
      end

    %Finding{
      rule_module: __MODULE__,
      scope_key: slug,
      severity: :critical,
      message: "All replicas of #{slug} unhealthy: #{summary}",
      metadata:
        Map.merge(
          %{
            "project_slug" => slug,
            "replica_summary" => summary
          },
          burn_context
        )
    }
  end

  defp intent_skipped?(intent) do
    Map.get(intent, :paused, false) == true
  end
end

defmodule OpsCenter.Deploys.RollbackWatch do
  @moduledoc """
  B-2771: the safety net behind automated merges — a deploy that REGRESSES
  goes back, and the operator is paged.

  Owner directive 2026-11-15 ("branch created, gate, merge if it passes, if
  the error rate goes up, roll back and page"): after any deploy, if the
  project regresses within the soak window, repin to the previous ready
  artifact and file a finding (which pages alongside the situation the
  spike already formed).

  What counts as a regression (the owner's bound — deliberately sensitive):

    * a `health_transition` signal on the project (a replica/app going
      down or stale), or
    * an `error_rate_spike` log finding on the project,

  both observed AFTER the deploy's completion and INSIDE `@soak_hours` of
  it. These are the same observations the situation queue already ranks —
  this watch only adds the rollback reflex.

  Guardrails:

    * the latest Deployment for the project must be `completed` and inside
      the soak window;
    * the rollback goes to the previous READY artifact — none, no rollback;
    * one rollback per deploy: the watch only acts while the intent's
      `desired_version` still IS the regressing deploy's version (a repin,
      manual or otherwise, takes it out of play);
    * the repin rides the normal reconciler path — its swap health gates
      protect the rollback itself;
    * the finding is deduped per (deploy) trigger, so a long soak files one
      ticket.

  Every 5 min, leader-only. Never raises.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 250]

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Insight.Signal

  require Ash.Query
  require Logger

  @soak_hours 2

  @impl Oban.Worker
  def perform(_job) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      # B-2801: Oban rejects a bare list return — the rollbacks land in the
      # logs and the finding.
      run(DateTime.utc_now())
      :ok
    else
      :ok
    end
  rescue
    e ->
      Logger.warning("RollbackWatch failed: #{Exception.message(e)}")
      :ok
  end

  @doc "One pass. Returns the rollbacks it performed."
  @spec run(DateTime.t()) :: [map()]
  def run(now \\ DateTime.utc_now()) do
    soak_ago = DateTime.shift(now, hour: -@soak_hours)
    {:ok, projects} = Ash.read(Project, authorize?: false)

    Enum.flat_map(projects, fn project ->
      case decide(project, soak_ago, now) do
        nil -> []
        rollback -> [rollback]
      end
    end)
  end

  # --- the decision -----------------------------------------------------------

  defp decide(project, soak_ago, now) do
    with {:ok, [latest | _]} <- latest_deploy(project, soak_ago),
         {:ok, [previous | _]} <- previous_artifact(project, latest),
         {:ok, [intent | _]} <- intent(project),
         true <- intent.desired_version == latest.version,
         [_ | _] = regressions <- regressions(project, latest, soak_ago, now) do
      roll_back(project, latest, previous, regressions)
    else
      _ -> nil
    end
  end

  defp latest_deploy(project, soak_ago) do
    Deployment
    |> Ash.Query.filter(project_id == ^project.id and status == :completed and completed_at >= ^soak_ago)
    |> Ash.Query.sort(completed_at: :desc)
    |> Ash.Query.limit(3)
    |> Ash.read(authorize?: false)
  end

  defp channel_rolled_back(project, version) do
    OpsCenter.ReleaseChannel.Rollout.rolled_back(project, version)
  rescue
    e -> Logger.warning("RollbackWatch: release channel not told: #{Exception.message(e)}")
  end

  # B-4874: an artifact built for a release that never rolled out (waiting for
  # approval, notify mode, superseded) is not a rollback target.
  defp previous_artifact(project, latest) do
    applied = applied_release_tags()

    ready =
      BuildArtifact
      |> Ash.Query.filter(project_id == ^project.id and status == :ready)
      |> Ash.Query.sort(build_finished_at: :desc)
      |> Ash.Query.limit(10)
      |> Ash.read!(authorize?: false)
      |> Enum.reject(&(&1.artifact_hash == latest.version))
      |> Enum.reject(&(is_binary(&1.release_tag) and &1.release_tag not in applied))

    {:ok, ready}
  end

  defp applied_release_tags do
    OpsCenter.Domain.ReleaseCandidate
    |> Ash.Query.filter(state in [:done, :rolling_out, :rolled_back])
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.version)
  end

  defp intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read(authorize?: false)
  end

  # The owner's bound: a health transition or an error-rate spike on this
  # project, observed after the deploy completed. Both ride the signal
  # store (B-2479), so this read is one query per project.
  defp regressions(project, latest, soak_ago, now) do
    since = latest.completed_at || soak_ago

    Signal
    |> Ash.Query.filter(kind in [:health_transition, :log_finding] and observed_at > ^since and observed_at <= ^now)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(fn signal ->
      "project:#{project.slug}" in (signal.entities || []) and
        (signal.kind == :health_transition or
           (signal.kind == :log_finding and signal.facts["rule_name"] == "error_rate_spike"))
    end)
  end

  # --- the action ------------------------------------------------------------

  defp roll_back(project, latest, previous, regressions) do
    with {:ok, [intent | _]} <- intent(project),
         {:ok, _} <-
           intent
           |> Ash.Changeset.for_update(:update, %{
             desired_version: previous.artifact_hash,
             source_ref: previous.source_ref,
             desired_version_set_at: DateTime.utc_now()
           })
           |> Ash.update(authorize?: false) do
      Logger.warning(
        "RollbackWatch: #{project.slug} regressed after deploy #{String.slice(latest.version, 0, 12)} " <>
          "(#{length(regressions)} regression(s) in the soak window) — repinned to " <>
          String.slice(previous.artifact_hash, 0, 12)
      )

      file_finding(project, latest, previous, regressions)

      # B-4874: a regressed platform release pauses the release channel.
      channel_rolled_back(project, latest.version)

      %{
        project: project.slug,
        rolled_back_to: previous.artifact_hash,
        regressions: length(regressions)
      }
    end
  end

  defp file_finding(project, latest, previous, regressions) do
    names = Enum.map_join(regressions, ", ", &regression_name/1)

    OpsCenter.Domain.AgentFindingFile
    |> Ash.ActionInput.for_action(:file, %{
      trigger_type: "rollback_watch",
      trigger_id: "deploy-rollback/#{project.slug}/#{latest.version}",
      title:
        "Deploy of #{project.slug} rolled back automatically (#{String.slice(latest.version, 0, 12)} → #{String.slice(previous.artifact_hash, 0, 12)})",
      summary:
        "#{length(regressions)} regression(s) within the #{@soak_hours}h soak window after the deploy: #{names}. " <>
          "RollbackWatch repinned the project to the previous ready artifact.",
      recommended_action:
        "Investigate whether the rolled-back change is at fault, and re-merge once understood. " <>
          "If the regressions persist on the PREVIOUS artifact too, the deploy was not the cause — " <>
          "the situation queue holds the evidence.",
      severity: "critical"
    })
    |> Ash.run_action(authorize?: false)
  rescue
    e -> Logger.warning("RollbackWatch: finding not filed: #{Exception.message(e)}")
  end

  defp regression_name(signal) do
    rule = signal.facts["rule_name"] || signal.facts["rule"]

    "#{signal.kind}#{if(rule in [nil, ""], do: "", else: " #{rule}")} @ #{signal.observed_at}"
  end
end

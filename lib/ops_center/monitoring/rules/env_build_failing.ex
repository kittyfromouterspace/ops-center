defmodule OpsCenter.Monitoring.Rules.EnvBuildFailing do
  @moduledoc """
  B-1613: **a project's env file cannot be built.**

  `Actuators.Fusebox` builds each VM's env with `EnvBuilder.build/3` and, when
  that raises, logs a warning and hands fusebox `env_content: nil` — which
  fusebox treats as "keep the file you have". The VM then boots on a STALE env
  and every signal says converged.

  That is exactly what happened to ops_center from 2026-09-10 to 2026-09-27: a
  binding to a secret that no longer decrypted (`GITHUB_TOKEN` →
  `{:ok, :error}`, Cloak's shape for a failed auth tag) tripped B-1456's
  non-binary guard on EVERY deploy. Seventeen days of self-deploys ran on the
  09-10 env: the node prefix and CLUSTER_NODES named a garbage-collected
  artifact's overlay IPs, the two replicas never clustered, and every log read
  answered from half the fleet. Behind the frozen file sat a second trap: a
  fresh ops_center env would have carried NO `DATABASE_URL` (B-1455 moved it
  to the sealed bundle, which ops_center — the issuer — never fetches), so the
  first successful env write would have blacked out the control plane.

  ## Detection

  For every project with target servers, build its env for the first target
  (secret resolution is server-independent). A raise is a finding. For
  ops_center, a built env without `DATABASE_URL` is also a finding.

  One finding per project; `scope_key` is the slug. Cross-project.

  ## Bounded evaluation (2026-11-20 rule_evaluate_timeout)

  The env build resolves EVERY secret binding for the project, and the rule
  runs inside the per-rule evaluation budget (15s). The original sequential
  implementation also resolved every binding TWICE per project (build_map +
  build, and build re-runs build_map internally) — enough for one slow or
  hanging binding to blow the budget and get the rule killed, leaving the
  blind spot this rule exists to close, with zero signal about WHICH project
  hung (live 2026-11-20: `EnvBuildFailing` rule_evaluate_timeout).

  The checks now run CONCURRENTLY under `OpsCenter.TaskSupervisor` with a
  per-project budget (`config :ops_center,
  :env_build_failing_check_timeout_ms`, default 10s): total cost is the max
  per project, not the sum, and a hung build becomes a critical finding
  naming the project instead of a dead rule.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.Project
  alias OpsCenter.Monitoring.Finding

  @check_timeout_key :env_build_failing_check_timeout_ms
  @default_check_timeout_ms 10_000

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note:
        "A binding points at a secret that is missing / undecryptable, or an env key is invalid — a secret or binding decision."
    }

  @impl true
  def runbook_path, do: "env-build-failing.md"

  @impl true
  def route, do: :page

  @impl true
  def remediation_hint do
    "The reconciler cannot build this project's env, so every deploy boots on the OLD env file " <>
      "while reporting converged. The alert names the failing key. For a binding to an " <>
      "undecryptable secret: re-set the secret or remove the binding (get_env / remove_binding). " <>
      "Pause the project first if the fresh env would change more than the fix — see " <>
      "env-build-failing.md for the pause → fix → diff → resume recipe."
  end

  @impl true
  def evaluate do
    case safe_read(Project) do
      {:ok, projects} ->
        projects
        |> Enum.filter(&match?([_ | _], &1.target_servers))
        |> run_bounded()

      _ ->
        []
    end
  end

  @doc false
  def check(%{slug: slug, target_servers: [server | _]} = project) do
    env = EnvBuilder.build_map(project, server)
    # The B-1456 per-pair guard is what the actuator's build/3 enforces at
    # render time — run it against the SAME map. build/3 would re-resolve
    # every secret binding a second time; inside the per-rule budget that
    # double resolution is dead weight (see the moduledoc).
    :ok = EnvBuilder.validate_built_env!(slug, env)

    if slug == "ops_center" and not Map.has_key?(env, "DATABASE_URL") do
      [
        finding(
          slug,
          "ops_center's env has NO DATABASE_URL — the next env write would boot the control plane without a database"
        )
      ]
    else
      []
    end
  rescue
    e -> [finding(slug, "env build fails: " <> String.slice(Exception.message(e), 0, 300))]
  end

  # One build per project, concurrently: total cost is the max per project,
  # not the sum, so a slow project cannot starve the rest of the rule.
  defp run_bounded(projects) do
    tasks =
      Enum.map(projects, fn project ->
        {m, f} = check_mf()
        Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, m, f, [project])
      end)

    tasks
    |> Enum.zip(projects)
    |> Enum.flat_map(fn {task, project} ->
      case Task.yield(task, check_timeout_ms()) do
        {:ok, findings} ->
          findings

        {:exit, reason} ->
          [hang_finding(project, "env build task exited: " <> inspect(reason, limit: 5))]

        nil ->
          Task.shutdown(task, :brutal_kill)
          [hang_finding(project, nil)]
      end
    end)
  end

  # Test seam (B-3051): the per-project build the budget bounds. Lets a test make
  # the build deterministically slower than the budget instead of racing a 1 ms
  # deadline against how fast this machine happens to build an env.
  defp check_mf, do: Application.get_env(:ops_center, :env_build_failing_check_mf, {__MODULE__, :check})

  defp check_timeout_ms do
    Application.get_env(:ops_center, @check_timeout_key, @default_check_timeout_ms)
  end

  defp hang_finding(project, detail) do
    slug = project.slug
    timeout_s = div(check_timeout_ms(), 1000)

    message =
      if is_nil(detail) do
        "#{slug}: env build HANGS (> #{timeout_s}s, killed) — the secret/binding resolution is stuck. " <>
          "A raise would have been reported instead: inspect this project's bindings " <>
          "(get_env / ContainerBinding.list_for_project). This finding replaces the old behavior " <>
          "where one hung build ate the whole rule budget silently."
      else
        "#{slug}: env build task exited: #{detail}"
      end

    %Finding{
      rule_module: __MODULE__,
      scope_key: slug,
      severity: :critical,
      message: message,
      metadata: %{
        "project_slug" => slug,
        "timeout_ms" => check_timeout_ms(),
        "hung" => is_nil(detail)
      }
    }
  end

  defp finding(slug, message) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: slug,
      severity: :critical,
      message: "#{slug}: #{message}",
      metadata: %{"project_slug" => slug}
    }
  end
end

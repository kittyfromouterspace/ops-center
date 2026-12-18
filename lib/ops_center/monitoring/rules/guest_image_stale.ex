defmodule OpsCenter.Monitoring.Rules.GuestImageStale do
  @moduledoc """
  B-1071: **a running replica is serving a userspace that was built a long time ago.**

  ## The gap this closes

  Every other update signal describes the HOST. `HostUpdatesPending` watches the
  host kernel and the distro's reboot marker; `fleet-package-scan` watches host
  packages and the services running superseded libraries. None of them describe
  the layer the applications actually run in.

  Apps run in Firecracker VMs on Alpine images baked at BUILD time. Nothing
  refreshes a running VM's rootfs — not `unattended-upgrades` (that is the host's
  apt; the guest has its own package set), and not the nightly
  `prebake-images.timer` (that builds NEW base images, while a running VM keeps
  the one it booted). A project's guest userspace is therefore frozen at its last
  build, indefinitely, and the only thing that moves it is another deploy.

  Measured 2026-09-06, every one of these `health: ok` and converged:

    * `third_app` on a compute host AND a compute host — built 2026-07-27, 41 days
    * `blog` on both — 12 days
    * `build_agent` on a build host — 7 days

  ## Why this reads BuildArtifact and not the filesystem

  The first version of this rule asked Fusebox for the age of the image FILE each
  VM booted. That was wrong in a way worth recording, because it failed silently:

    * `recovery.json` records the SOURCE image path, and on several hosts that
      file no longer exists — the VM runs from a per-instance `rootfs.ext4` copy
      and the source image was reaped. Fusebox then reported nothing at all for
      those VMs, so `build_agent` on a build host was invisible.
    * The per-instance `rootfs.ext4` is created when the VM STARTS, so its mtime
      is the restart time, not the build time. Substituting it would have made
      the oldest VMs look the freshest every time they bounced.

  `BuildArtifact.build_finished_at` is the actual moment the image was built, it
  is keyed by `artifact_hash` which is exactly `ReplicaState.observed_version`
  (both full 64-char hashes), and it survives any filesystem GC. It also covers
  BOTH hosts a project runs on, which the filesystem approach only did by luck.

  ## Scope and exclusions

  Per (server, project, placement) — `example_app` runs `default`, `ingest`,
  `compute`, `build` and `parse` placements, and each carries its own image, so
  each gets its own row. The key is stable across deploys (it does NOT use
  `vm_name`, which embeds the artifact hash and would churn a new scope on every
  release, so a resolved alert could never be matched to its successor).

  `:bare_metal` projects are excluded. `fusebox` is the only one: it runs on the
  host, not in a guest, so its openssl is the host's openssl and is covered by
  `HostUpdatesPending`. Its build age is a code-freshness question, not a
  userspace-CVE one, and folding the two together would blunt both.

  Replicas whose heartbeat has gone stale are skipped — a VM that is not running
  is `HostSilent`'s problem, and reporting a stale image on a dead replica is
  noise on top of an outage.

  ## Tier: notify

  Never a page. Nothing is down, and the remedy — a redeploy, which rebuilds the
  image — is a scheduled action. 14 days warn, 30 days critical: the nightly
  prebake means a fresher base is always available, so two weeks is already well
  past "we could have had newer".
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :agent, action: :rebuild_guest_image, note: "Same-commit image rebuild (B-1599)."}

  @warn_age_s 14 * 24 * 3600
  @crit_age_s 30 * 24 * 3600

  # A replica that has not heart-beaten in this long is not running; its image
  # age is not the interesting fact about it.
  @heartbeat_stale_s 900

  # Deployed to the host, not into a guest. See moduledoc.
  @excluded_strategies [:bare_metal]

  @impl true
  def runbook_path, do: "guest-image-stale.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  @impl true
  def shadow_until, do: ~U[2026-09-13 00:00:00Z]

  @impl true
  def remediation_hint do
    "This replica is running a userspace baked at its last build; guest packages " <>
      "do not update in place. The fix is a REDEPLOY of that project, which " <>
      "rebuilds the image from the current Alpine base — not a host reboot (the " <>
      "host kernel and the guest userspace are unrelated here) and not `apk " <>
      "upgrade` inside the VM (the rootfs is recreated from the image on next " <>
      "start, so in-VM changes are discarded). If there is no code change to " <>
      "ship, rebuilding the same commit is enough: propose `rebuild_guest_image` " <>
      "{project} (B-1599) — it re-runs the deployed commit's build only. It is approved " <>
      "by policy when the project has live replicas on two servers; a single-homed " <>
      "project's rebuild waits for a human, who picks the window. " <>
      "See guest-image-stale.md."
  end

  @impl true
  def evaluate do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server),
         {:ok, artifacts} <- safe_read(BuildArtifact) do
      findings(replicas, projects, servers, artifacts)
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core. Public so the matrix is testable without a fleet.

  `artifacts` only needs `artifact_hash` and `build_finished_at`; `projects`
  needs `id`, `slug` and `deploy_strategy`; `servers` needs `id` and `name`.
  """
  def findings(replicas, projects, servers, artifacts, now \\ DateTime.utc_now()) do
    project_by_id = Map.new(projects, &{&1.id, &1})
    server_by_id = Map.new(servers, &{&1.id, &1})

    built_at_by_hash =
      artifacts
      |> Enum.filter(&match?(%DateTime{}, Map.get(&1, :build_finished_at)))
      |> Map.new(&{Map.get(&1, :artifact_hash), Map.get(&1, :build_finished_at)})

    Enum.flat_map(replicas, fn replica ->
      project = Map.get(project_by_id, Map.get(replica, :project_id))
      server = Map.get(server_by_id, Map.get(replica, :server_id))
      built_at = Map.get(built_at_by_hash, Map.get(replica, :observed_version))

      cond do
        # Unknown, in every direction, is silence — never an all-clear and never
        # an invented finding. A replica with no artifact row is real (B-383: a
        # post-hoc dependent is onboarded without one).
        is_nil(project) or is_nil(server) or is_nil(built_at) -> []
        Map.get(project, :deploy_strategy) in @excluded_strategies -> []
        not heartbeat_fresh?(replica, now) -> []
        true -> finding_for(replica, project, server, built_at, now)
      end
    end)
  end

  defp finding_for(replica, project, server, built_at, now) do
    age = DateTime.diff(now, built_at, :second)

    cond do
      age >= @crit_age_s -> [finding(:critical, replica, project, server, built_at, age)]
      age >= @warn_age_s -> [finding(:warning, replica, project, server, built_at, age)]
      true -> []
    end
  end

  defp finding(severity, replica, project, server, built_at, age) do
    days = div(age, 86_400)
    slug = Map.get(project, :slug)
    name = Map.get(server, :name)

    %Finding{
      rule_module: __MODULE__,
      scope_key: scope_key(name, slug, Map.get(replica, :placement_name)),
      severity: severity,
      message:
        "#{slug} on #{name} is running a userspace built #{days} days ago " <>
          "(#{severity}). Guest packages do not update in place, so this replica " <>
          "has served that image since it was built, however healthy it looks. " <>
          "A redeploy rebuilds it.",
      metadata: %{
        "server" => name,
        "project" => slug,
        "placement" => Map.get(replica, :placement_name),
        "vm_name" => Map.get(replica, :vm_name),
        "artifact_hash" => Map.get(replica, :observed_version),
        "built_at" => DateTime.to_iso8601(built_at),
        "age_s" => age,
        "age_days" => days,
        "warn_age_days" => div(@warn_age_s, 86_400),
        "crit_age_days" => div(@crit_age_s, 86_400)
      }
    }
  end

  # Stable across deploys: deliberately NOT `vm_name`, which embeds the artifact
  # hash and would mint a fresh scope on every release.
  defp scope_key(server, slug, placement) when placement in [nil, "", "default"], do: "#{server}/#{slug}"

  defp scope_key(server, slug, placement), do: "#{server}/#{slug}/#{placement}"

  defp heartbeat_fresh?(replica, now) do
    case Map.get(replica, :last_heartbeat_at) do
      %DateTime{} = ts -> DateTime.diff(now, ts, :second) < @heartbeat_stale_s
      _ -> false
    end
  end
end

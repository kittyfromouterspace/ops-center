defmodule OpsCenter.Jobs.DependencyFreshnessCheck do
  @moduledoc """
  B-058: daily sweep that fires DepVulnerable / DepOutdated alerts for all projects.

  Runs at 06:00 UTC. For each project's latest DependencySnapshot:
  - Joins locked versions against dep_package_advisories to find active CVEs.
  - Fires DepVulnerable (NOTIFY — see below) for active advisories not
    already suppressed.
  - Fires DepOutdated (info) when any direct dep is ≥2 minor versions behind
    dep_package_cache.latest_version AND the snapshot is >14 days old.

  B-1071: this previously read "notify; page if critical". That was never
  expressible — `Monitoring.rule_tier/2` is `if shadow, do: :dashboard, else:
  rule_module.route()`, so the tier comes from the RULE and nothing about the
  finding's severity is consulted. `DepVulnerable.route/0` is now an explicit
  `:notify`; a critical CVSS advisory is still recorded and displayed as
  `:critical`, it simply does not page. Remedying one takes a build, not a
  wake-up.

  The DepPackageChecker also fires DepVulnerable within 24h of a new advisory
  being published. This daily job is the "summary pass" that catches anything
  the per-package checker missed and refreshes alert state after suppression
  windows expire.
  """

  use Oban.Worker, queue: :default, max_attempts: 2

  alias OpsCenter.Domain.AdvisoryWaiver
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.DependencySnapshot
  alias OpsCenter.Domain.DepPackageAdvisory
  alias OpsCenter.Domain.DepPackageCache
  alias OpsCenter.Domain.Project
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DepOutdated
  alias OpsCenter.Monitoring.Rules.DepVulnerable

  require Logger

  @outdated_snapshot_days 14

  @impl Oban.Worker
  def perform(_job) do
    projects = load_projects()
    snapshots_by_project = load_latest_snapshots(Enum.map(projects, & &1.id))
    cache = load_package_cache()

    # B-1071: collect every finding, then submit ONCE.
    #
    # This used to call `AlertManager.submit_findings([one_finding])` per
    # advisory. Each call is a GenServer cast whose handler runs
    # `dispatch_findings/1`, and that reads the ENTIRE active-alert table to
    # build its lookup — so N advisories meant N casts and N full table reads,
    # O(n^2) in the number of findings.
    #
    # With zero advisories, which is all this job had ever seen, that was free.
    # The first real run produced 309 and took over two minutes to drain the
    # mailbox, materialising alerts in a slow trickle (17 -> 43 -> 71 -> 88) long
    # after `perform/1` had returned `:ok`. Anything looking immediately
    # afterwards saw an empty result and concluded nothing had fired.
    findings =
      Enum.flat_map(projects, fn project ->
        project_findings(project, Map.get(snapshots_by_project, project.id), cache)
      end)

    if findings != [] do
      Logger.info("DependencyFreshnessCheck: submitting #{length(findings)} finding(s)")
      AlertManager.submit_findings(findings)
    end

    resolve_fixed(projects, snapshots_by_project, cache, findings)

    :ok
  end

  # B-1430: close alerts whose vulnerability has actually been FIXED.
  #
  # Nothing else can. DepVulnerable/DepOutdated are `job_fired?`, so
  # MonitoringTick excludes them from absence-resolution (B-1071) and
  # ProjectMonitor is excluded too (B-1415); and `submit_findings/1` reaches
  # the UPSERT-ONLY `dispatch_findings/1`. So an alert could be raised and
  # re-upserted forever but never closed — fix the dependency, rebuild,
  # redeploy, rescan, and it stayed active. A board that only accumulates is
  # untrustworthy in the same way the false-clean board was, just inverted.
  #
  # This job is the one caller entitled to resolve by absence, because it is a
  # FULL sweep: it loads every project and every snapshot, so its finding set
  # is complete rather than partial.
  #
  # Four fences, because getting this wrong recreates exactly what B-1415 and
  # B-1426 were written to fix:
  #
  #   1. NEVER resolve on data we could not read. load_projects/0 and
  #      load_package_cache/0 both return empty on error, so from here "there
  #      are no projects" and "the database was unreachable" look identical.
  #      Both abort, because absence of evidence is not evidence of absence.
  #   2. Only projects actually SWEPT. A project with no snapshot yields no
  #      findings — which means "unknown", not "fixed" — so its alerts hold.
  #   3. Only scope keys this job OWNS. DepPackageChecker also fires
  #      DepVulnerable, with a BARE `package@version` key, while this job emits
  #      `project/package@version`. Resolving rule-wide would wipe every
  #      checker alert on every run. Match the `slug/` prefix only.
  #   4. Say so in the log. Distinguishing a genuine fix from a silent wipe is
  #      what cost two days; a resolution that leaves no trace repeats that.
  defp resolve_fixed(projects, snapshots_by_project, cache, findings) do
    cond do
      projects == [] ->
        Logger.warning(
          "DependencyFreshnessCheck: no projects readable — skipping resolution entirely " <>
            "(cannot tell an empty fleet from an unreadable database)"
        )

      cache == %{} ->
        Logger.warning(
          "DependencyFreshnessCheck: package cache empty — skipping resolution entirely " <>
            "(every finding would be absent for the wrong reason)"
        )

      true ->
        do_resolve_fixed(projects, snapshots_by_project, findings)
    end
  end

  defp do_resolve_fixed(projects, snapshots_by_project, findings) do
    swept =
      projects
      |> Enum.filter(&Map.has_key?(snapshots_by_project, &1.id))
      |> MapSet.new(& &1.slug)

    stale = stale_alerts(open_alerts(), swept, findings)

    Enum.each(stale, fn alert ->
      Logger.info(
        "DependencyFreshnessCheck: resolving #{alert.alert_type}/#{alert.service_name} — " <>
          "no longer present in the current lockfile (B-1430)"
      )
    end)

    stale
    |> Enum.group_by(& &1.alert_type, & &1.service_name)
    |> Enum.each(fn
      {:dep_vulnerable, keys} -> Monitoring.resolve_scoped(DepVulnerable, keys)
      {:dep_outdated, keys} -> Monitoring.resolve_scoped(DepOutdated, keys)
      _ -> :ok
    end)
  end

  @doc """
  Which active alerts this run has shown to be FIXED.

  Pure, and public, so fences 2 and 3 are testable without a database. Today's
  lesson (B-1426) was that a branch which never executes in test is not
  verified, and the branches that matter here are the ones that decide NOT to
  resolve — the ones a passing integration test would never exercise.
  """
  @spec stale_alerts([map()], MapSet.t(String.t()), [Finding.t()]) :: [map()]
  def stale_alerts(active, swept_slugs, findings) do
    still_firing = MapSet.new(findings, & &1.scope_key)

    active
    |> Enum.filter(&ours?(&1, swept_slugs))
    |> Enum.reject(&MapSet.member?(still_firing, &1.service_name))
  end

  # Fence 3. A DepVulnerable key is ours only when it is project-prefixed AND
  # that project was swept this run; DepPackageChecker's bare `pkg@version`
  # keys have no "/" and are never touched. DepOutdated is keyed `slug/pkg`
  # since B-2318; a legacy bare-`slug` row is still ours, so the first sweep
  # after the split resolves it (nothing fires on that key any more).
  defp ours?(%{alert_type: :dep_vulnerable, service_name: name}, swept) do
    case String.split(name, "/", parts: 2) do
      [slug, _rest] -> MapSet.member?(swept, slug)
      _ -> false
    end
  end

  defp ours?(%{alert_type: :dep_outdated, service_name: name}, swept) do
    name |> String.split("/", parts: 2) |> hd() |> then(&MapSet.member?(swept, &1))
  end

  defp ours?(_alert, _swept), do: false

  # Active AND acknowledged (B-1538's `:open`). Reading only `:active` meant a
  # muted alert could never be resolved by this sweep, even once the advisory
  # was gone or waived: 2026-10-21 the cloak/braces waivers closed nothing,
  # because every one of those alerts was under a weekly ack.
  @doc false
  def open_alerts do
    case Alert.open(authorize?: false) do
      {:ok, alerts} -> alerts
      _ -> []
    end
  end

  defp load_projects do
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} -> projects
      _ -> []
    end
  end

  defp load_latest_snapshots(project_ids) do
    case Ash.read(DependencySnapshot, authorize?: false) do
      {:ok, all} ->
        all
        |> Enum.filter(&(&1.project_id in project_ids))
        |> Enum.group_by(& &1.project_id)
        |> Map.new(fn {pid, snaps} ->
          latest = Enum.max_by(snaps, & &1.inserted_at, DateTime)
          {pid, latest}
        end)

      _ ->
        %{}
    end
  end

  defp load_package_cache do
    case Ash.read(DepPackageCache, authorize?: false) do
      {:ok, rows} -> Map.new(rows, &{{&1.name, &1.ecosystem}, &1})
      _ -> %{}
    end
  end

  defp project_findings(_project, nil, _cache), do: []

  defp project_findings(project, snapshot, cache) do
    vulnerable_findings(project, snapshot) ++ outdated_findings(project, snapshot, cache)
  end

  defp vulnerable_findings(project, snapshot) do
    pairs = build_version_pairs(snapshot)

    if pairs == [] do
      []
    else
      pair_set = MapSet.new(pairs, &{&1.name, &1.version, &1.ecosystem})

      case DepPackageAdvisory.list_active(authorize?: false) do
        {:ok, advisories} ->
          advisories
          |> applicable_advisories(pair_set, active_waivers(), project.slug)
          |> Enum.group_by(&{&1.package_name, &1.version})
          |> Enum.map(fn {_pkg, group} -> vulnerable_finding(project, group) end)

        {:error, reason} ->
          Logger.warning("DependencyFreshnessCheck: advisory lookup failed for #{project.slug}: #{inspect(reason)}")

          []
      end
    end
  end

  @doc """
  The advisories that apply to a project (pure): they match a locked
  `{package, version, ecosystem}` and are not waived for it.
  """
  @spec applicable_advisories([map()], MapSet.t(), [map()], String.t()) :: [map()]
  def applicable_advisories(advisories, pair_set, waivers, project_slug) do
    advisories
    |> Enum.filter(&MapSet.member?(pair_set, {&1.package_name, &1.version, &1.ecosystem}))
    |> Enum.reject(&AdvisoryWaiver.waived?(waivers, &1.package_name, &1.ghsa_id, project_slug))
  end

  # A waiver is a recorded "not affected". Fail CLOSED on a read error: no
  # waivers applies, so the advisory alerts, rather than a DB blip silently
  # dropping every waived-or-not advisory.
  defp active_waivers do
    case AdvisoryWaiver.active(authorize?: false) do
      {:ok, waivers} -> waivers
      _ -> []
    end
  rescue
    _ -> []
  end

  # B-1432: carry the advisory's real rating into the alert instead of
  # collapsing everything but "critical" into :warning. Alert severity drives
  # display, ordering and the Discord colour — NOT paging, which is decided by
  # the rule's tier — so a truthful rating here costs nothing and makes a
  # critical visible at a glance. An unrated advisory stays :warning rather
  # than dropping to :info: unclassified is not harmless, and every ALPINE-CVE
  # entry is unrated.
  defp alert_severity("critical"), do: :critical
  defp alert_severity("low"), do: :info
  defp alert_severity(_other), do: :warning

  # Lower is worse, so `Enum.min_by/2` selects the most severe. An unrated
  # advisory ranks ABOVE "low" deliberately: unrated means unclassified, not
  # harmless, and every ALPINE-CVE entry is unrated.
  defp severity_rank("critical"), do: 0
  defp severity_rank("high"), do: 1
  defp severity_rank("moderate"), do: 2
  defp severity_rank("unknown"), do: 3
  defp severity_rank(nil), do: 3
  defp severity_rank("low"), do: 4
  defp severity_rank(_), do: 3

  # B-1432: each pair carries its ECOSYSTEM. Matching on {name, version} alone
  # is wrong whenever a package name exists in more than one ecosystem, and
  # `nanoid` does: other_app's mix.lock has the Elixir Hex package
  # nanoid 2.1.0, and it was being matched against the npm advisories for the
  # entirely unrelated JavaScript nanoid (GHSA-28wg-ghj8-5hjv and friends).
  # That alert was a false positive that could never be resolved, because the
  # finding was genuinely being re-produced on every sweep.
  #
  # DepPackageAdvisory has carried an `ecosystem` attribute all along
  # (:elixir | :javascript | :alpine); the join simply ignored it.
  @doc """
  Locked `%{name, version, ecosystem}` triples for a snapshot.

  Public so the ecosystem tagging is testable without a database — the bug it
  fixes (Hex `nanoid` matched against npm `nanoid` advisories) was invisible
  from every unit test because the join happened deep inside a DB-backed sweep.
  """
  def build_version_pairs(snapshot) do
    lock_pairs(snapshot.elixir_lock, :elixir) ++ lock_pairs(snapshot.js_lock, :javascript)
  end

  defp lock_pairs(lock, ecosystem) when is_map(lock) do
    Enum.map(lock, fn {name, version} ->
      %{name: name, version: version, ecosystem: ecosystem}
    end)
  end

  defp lock_pairs(_lock, _ecosystem), do: []

  # B-1071: one finding per (package, version), carrying the WORST severity among
  # the advisories against it.
  #
  # `scope_key` is `project/package@version`, so several advisories on the same
  # package necessarily collapse into a single alert — and firing them one by one
  # meant whichever landed last set the severity. Observed: ash_authentication
  # 4.13.7 carries 4 advisories (one CRITICAL — OAuth2/OIDC account takeover —
  # and three unrated), and the alert displayed as `warning` because an unrated
  # one happened to be written last. tar 7.4.3 carries 12, spanning critical to
  # moderate.
  #
  # Severity now comes from the worst of the group, and the message names the
  # whole set, so a critical cannot hide behind a later sibling.
  defp vulnerable_finding(project, advisories) when is_list(advisories) do
    advisory = Enum.min_by(advisories, &severity_rank(&1.cvss_rating))
    others = length(advisories) - 1
    severity = alert_severity(advisory.cvss_rating)

    %Finding{
      rule_module: DepVulnerable,
      scope_key: "#{project.slug}/#{advisory.package_name}@#{advisory.version}",
      severity: severity,
      message:
        "#{project.slug}: #{advisory.package_name} #{advisory.version} has active advisory #{advisory.ghsa_id}" <>
          if(advisory.summary, do: ": #{advisory.summary}", else: "") <>
          if(others > 0, do: " (+#{others} more advisory(ies) on this package)", else: ""),
      metadata: %{
        "project_slug" => project.slug,
        "package_name" => advisory.package_name,
        "version" => advisory.version,
        "ghsa_id" => advisory.ghsa_id,
        "cvss_score" => advisory.cvss_score,
        "cvss_rating" => advisory.cvss_rating,
        "html_url" => advisory.html_url,
        "advisories_url" => "https://hex.pm/packages/#{advisory.package_name}/advisories"
      }
    }
  end

  defp outdated_findings(project, snapshot, cache) do
    if stale_snapshot?(snapshot) do
      direct_deps = List.wrap(snapshot.elixir_direct)

      age_days = DateTime.diff(DateTime.utc_now(), snapshot.inserted_at, :day)

      # B-2318: ONE alert per outdated package (like dep_vulnerable), not one per
      # project listing them all. "Three new library versions" is three rows an
      # agent batch can fold into one PR, each resolving on its own as its bump
      # lands — the per-project row could only resolve when the LAST one did.
      for dep_name <- direct_deps,
          current = snapshot.elixir_lock && Map.get(snapshot.elixir_lock, dep_name),
          cached = Map.get(cache, {dep_name, :elixir}),
          latest = cached && cached.latest_version,
          outdated_by_two_minor?(current, latest) do
        %Finding{
          rule_module: DepOutdated,
          scope_key: "#{project.slug}/#{dep_name}",
          project: project.slug,
          severity: :info,
          message: "#{project.slug}: #{dep_name} #{current} → #{latest} (≥2 minor versions behind)",
          metadata: %{
            "project_slug" => project.slug,
            "package_name" => dep_name,
            "version" => current,
            "latest_version" => latest,
            "ecosystem" => "hex",
            "snapshot_age_days" => age_days
          }
        }
      end
    else
      []
    end
  end

  defp stale_snapshot?(snapshot) do
    DateTime.diff(DateTime.utc_now(), snapshot.inserted_at, :day) > @outdated_snapshot_days
  end

  defp outdated_by_two_minor?(nil, _), do: false
  defp outdated_by_two_minor?(_, nil), do: false

  defp outdated_by_two_minor?(current, latest) do
    with [c_major, c_minor | _] <- parse_version(current),
         [l_major, l_minor | _] <- parse_version(latest) do
      cond do
        l_major > c_major -> true
        l_major == c_major and l_minor >= c_minor + 2 -> true
        true -> false
      end
    else
      _ -> false
    end
  end

  defp parse_version(v) when is_binary(v) do
    v
    |> String.split(".")
    |> Enum.map(&Integer.parse/1)
    |> Enum.map(fn
      {n, _} -> n
      :error -> nil
    end)
    |> Enum.take_while(&is_integer/1)
  end

  defp parse_version(_), do: []
end

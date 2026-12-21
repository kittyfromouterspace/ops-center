defmodule OpsCenter.ReleaseChannel.Rollout do
  @moduledoc """
  B-4874: takes the newest open `ReleaseCandidate` one step further per tick
  (`ReleaseChannel.Worker`, every 2 minutes). State lives on the candidate
  row, so a tick that dies with the node it ran on (the control plane
  replacing itself) is picked up by the next node.

    * `discovered` → one build per platform project of the tag's commit, with
      `verify_tag` set: the builder refuses it unless the tag is signed by a
      key in the channel's `allowed_signers` and names that commit. Intents
      are not touched.
    * `building` → `ready` once every project has a ready artifact that
      records this tag and a signer, built from the tag's commit. A build
      refused for its tag rejects the release and pauses the channel.
    * `ready` → by mode: `:notify` reports and stays; `:approve` (or any
      release with breaking migrations) raises an `apply_release` proposal;
      `:auto` starts inside the channel's window.
    * `awaiting_approval` → `rolling_out` once a person approves.
    * `rolling_out` → repins `fusebox`, then `build_agent`, then `ops_center`,
      each only after the previous one converged on every replica server
      (same hash, healthy, fresh heartbeat). A step not converged within
      #{45} minutes fails the release and pauses the channel.

  `rolled_back/2` is RollbackWatch's hook: a repin away from a channel
  artifact marks the release `rolled_back` and pauses the channel.
  Every stop files a finding, so it pages like any other regression.
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.ReleaseChannel.Poller
  alias OpsCenter.ReleaseChannel.Signers

  require Ash.Query
  require Logger

  @trigger_type "release_channel"
  @step_timeout_s 45 * 60
  @build_timeout_s 3 * 3600
  @unverified_grace_s 10 * 60
  @heartbeat_fresh_s 5 * 60
  @rollback_window_s 6 * 3600

  @doc "Advance the open release, if any. Returns `:idle` or the candidate."
  def tick(now \\ DateTime.utc_now()) do
    case open_candidate() do
      nil -> :idle
      candidate -> guarded_advance(candidate, ReleaseChannel.get(), now)
    end
  rescue
    e ->
      Logger.error("ReleaseChannel.Rollout: tick failed: #{Exception.message(e)}")
      :idle
  end

  @doc """
  RollbackWatch repinned `project` away from `hash`. If that was a channel
  artifact, the release is marked rolled back and the channel pauses.
  """
  @spec rolled_back(map(), String.t()) :: :ok
  def rolled_back(project, hash) do
    since = DateTime.shift(DateTime.utc_now(), second: -@rollback_window_s)

    ReleaseCandidate
    |> Ash.Query.filter(state in [:rolling_out, :done])
    |> Ash.read!(authorize?: false)
    |> Enum.find(fn c ->
      c.artifacts[project.slug] == hash and
        (c.state == :rolling_out or is_nil(c.finished_at) or
           DateTime.after?(c.finished_at, since))
    end)
    |> case do
      nil ->
        :ok

      candidate ->
        now = DateTime.utc_now()
        reason = "#{candidate.version} rolled back on #{project.slug} after a regression"
        stop(candidate, :rolled_back, reason, now, pause: true)
        :ok
    end
  end

  # --- states -----------------------------------------------------------------

  # Channel off: nothing moves, and a rollout in progress stops (the operator
  # asked to hold). A release whose artifacts were signed by a key that is no
  # longer trusted is rejected before it can be approved or applied.
  defp guarded_advance(c, channel, now) do
    untrusted =
      if c.state in [:ready, :awaiting_approval, :rolling_out],
        do: untrusted_signers(c, channel),
        else: []

    cond do
      channel.channel == :off and c.state == :rolling_out ->
        stop(c, :failed, "channel switched off during the rollout", now)

      channel.channel == :off ->
        c

      untrusted != [] ->
        stop(
          c,
          :rejected,
          "signed by a key no longer in the release signers: #{Enum.join(untrusted, ", ")}",
          now,
          pause: true
        )

      true ->
        advance(c, channel, now)
    end
  end

  defp untrusted_signers(c, channel) do
    trusted = Signers.fingerprints(channel.allowed_signers)

    c.artifacts
    |> Enum.flat_map(fn {slug, hash} ->
      BuildArtifact
      |> Ash.Query.filter(project_id == ^project!(slug).id and artifact_hash == ^hash)
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.release_tag_signer)
    end)
    |> Enum.reject(&(&1 in trusted))
    |> Enum.uniq()
    |> Enum.map(&to_string/1)
  end

  defp advance(%{state: :discovered} = c, channel, now) do
    if channel.paused_at do
      c
    else
      results =
        for {slug, commit} <- c.tags do
          {slug, enqueue(project!(slug), commit, c.version)}
        end

      busy? = Enum.any?(results, fn {_, r} -> r == :busy end)

      case Enum.reject(results, fn {_, r} -> r in [:ok, :busy] end) do
        [] when busy? ->
          # a build of the same commit without this tag is in flight: wait for it
          c

        [] ->
          steps =
            Map.new(c.tags, fn {slug, _} -> {slug, %{"state" => "building", "at" => iso(now)}} end)

          record(c, %{state: :building, steps: steps}, now, "building", "verified builds queued")

        failed ->
          stop(c, :failed, "could not queue builds: #{inspect(failed)}", now)
      end
    end
  end

  defp advance(%{state: :building} = c, channel, now) do
    trusted = Signers.fingerprints(channel.allowed_signers)

    found =
      Map.new(c.tags, fn {slug, commit} ->
        {slug, verified_artifact(project!(slug), commit, c.version, trusted)}
      end)

    missing = for {slug, nil} <- found, do: slug

    cond do
      missing == [] ->
        record(
          c,
          %{state: :ready, artifacts: found},
          now,
          "ready",
          "verified builds of every project"
        )

      reason = refused(c, missing) ->
        stop(c, :rejected, reason, now, pause: true)

      reason = failed_build(c, missing, now) ->
        stop(c, :failed, reason, now)

      DateTime.diff(now, building_since(c)) > @build_timeout_s ->
        stop(
          c,
          :failed,
          "builds not ready after #{div(@build_timeout_s, 3600)}h: #{Enum.join(missing, ", ")}",
          now
        )

      true ->
        c
    end
  end

  defp advance(%{state: :ready} = c, channel, now) do
    cond do
      channel.paused_at ->
        c

      channel.mode == :approve or c.breaking_migrations ->
        raise_gate(c, now)

      channel.mode == :notify ->
        notify_once(c, now)

      channel.mode == :auto ->
        if ReleaseChannel.in_window?(channel, now),
          do: record(c, %{state: :rolling_out}, now, "rolling_out", "inside the window"),
          else: c
    end
  end

  defp advance(%{state: :awaiting_approval} = c, %{paused_at: paused}, _now) when not is_nil(paused), do: c

  defp advance(%{state: :awaiting_approval} = c, _channel, now) do
    case gate(c.approval_proposal_id) do
      :open -> record(c, %{state: :rolling_out}, now, "approved", "rollout starts")
      :waiting -> c
      {:closed, why} -> stop(c, :rejected, why, now)
    end
  end

  defp advance(%{state: :rolling_out} = c, channel, now) do
    if channel.paused_at do
      stop(c, :failed, "channel paused during the rollout: #{channel.paused_reason}", now)
    else
      case next_step(c) do
        nil ->
          finish(c, now)

        slug ->
          c = step(c, slug, now)

          # a step that just converged starts the next one in the same tick
          if get_in(c.steps, [slug, "state"]) == "done",
            do: advance(c, channel, now),
            else: c
      end
    end
  end

  # --- rollout steps -------------------------------------------------------------

  defp next_step(c) do
    Enum.find(Poller.platform(), fn slug ->
      Map.has_key?(c.artifacts, slug) and get_in(c.steps, [slug, "state"]) != "done"
    end)
  end

  defp step(c, slug, now) do
    project = project!(slug)
    hash = c.artifacts[slug]

    case get_in(c.steps, [slug, "state"]) do
      "applied" ->
        applied_at = parse_ts(get_in(c.steps, [slug, "at"]))

        cond do
          intent!(project).desired_version != hash ->
            stop(
              c,
              :failed,
              "#{slug} was repinned to #{short(intent!(project).desired_version)} by something else during its step; the release does not undo it",
              now,
              pause: true
            )

          converged?(project, hash) ->
            put_step(c, slug, "done", now, "#{slug} converged on #{short(hash)}")

          DateTime.diff(now, applied_at) > @step_timeout_s ->
            stop(
              c,
              :failed,
              "#{slug} did not converge on #{short(hash)} within #{div(@step_timeout_s, 60)} min",
              now,
              pause: true
            )

          true ->
            c
        end

      _ ->
        # pin first, then record: a node lost in between pins again (idempotent)
        ensure_pinned(project, hash, c.tags[slug], c.version)
        put_step(c, slug, "applied", now, "#{slug} → #{short(hash)}")
    end
  end

  defp ensure_pinned(project, hash, commit, version) do
    if project.branch != version do
      project
      |> Ash.Changeset.for_update(:adopt_as_system, %{branch: version})
      |> Ash.update!(authorize?: false)
    end

    intent = intent!(project)

    if intent.desired_version != hash do
      intent
      |> Ash.Changeset.for_update(:update, %{
        desired_version: hash,
        source_ref: commit,
        desired_version_set_at: DateTime.utc_now()
      })
      |> Ash.update!(authorize?: false)

      Logger.info("ReleaseChannel: repinned #{project.slug} → #{short(hash)} (#{version})")
    end

    :ok
  end

  defp converged?(project, hash) do
    servers =
      case intent!(project).replica_servers do
        [_ | _] = s -> s
        _ -> project.target_servers || []
      end

    fresh_after = DateTime.shift(DateTime.utc_now(), second: -@heartbeat_fresh_s)

    server_ids =
      Server
      |> Ash.Query.filter(name in ^servers)
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.id)

    good =
      ReplicaState
      |> Ash.Query.filter(
        project_id == ^project.id and server_id in ^server_ids and observed_version == ^hash and
          health == :ok and last_heartbeat_at > ^fresh_after
      )
      |> Ash.read!(authorize?: false)
      |> MapSet.new(& &1.server_id)

    servers != [] and length(server_ids) == length(servers) and
      MapSet.size(good) == length(server_ids)
  end

  defp finish(c, now) do
    record(c, %{state: :done, finished_at: now}, now, "done", "every platform project converged")
  end

  # --- builds ----------------------------------------------------------------------

  defp enqueue(project, commit, version) do
    attrs = %{
      project_id: project.id,
      source_ref: commit,
      source_branch: version,
      verify_tag: version
    }

    case BuildQueue
         |> Ash.Changeset.for_create(:enqueue, attrs)
         |> Ash.create(authorize?: false) do
      {:ok, _} ->
        # The enqueue is an upsert on a pending (project, commit): read back what
        # is actually queued. A build of the same commit without this tag (a push,
        # an rc on the same commit) is waited for, never counted as this one.
        BuildQueue
        |> Ash.Query.filter(project_id == ^project.id and source_ref == ^commit and status in [:queued, :building])
        |> Ash.read!(authorize?: false)
        |> case do
          [] -> {:error, :not_queued}
          rows -> if Enum.any?(rows, &(&1.verify_tag == version)), do: :ok, else: :busy
        end

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  defp building_since(c) do
    case Enum.find(Enum.reverse(c.events), &(&1["event"] == "building")) do
      %{"at" => at} -> parse_ts(at)
      _ -> c.updated_at
    end
  end

  defp verified_artifact(project, commit, version, trusted) do
    BuildArtifact
    |> Ash.Query.filter(
      project_id == ^project.id and status == :ready and source_ref == ^commit and
        release_tag == ^version and release_tag_signer in ^trusted
    )
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> case do
      [a] -> a.artifact_hash
      [] -> nil
    end
  end

  defp queue_rows(c, slug) do
    project = project!(slug)
    commit = c.tags[slug]

    BuildQueue
    |> Ash.Query.filter(project_id == ^project.id and source_ref == ^commit and verify_tag == ^c.version)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read!(authorize?: false)
  end

  defp refused(c, missing) do
    Enum.find_value(missing, fn slug ->
      case queue_rows(c, slug) do
        [%{status: :failed, error_message: msg} | _] when is_binary(msg) ->
          if msg =~ "refused", do: "#{slug}: #{msg}"

        _ ->
          nil
      end
    end)
  end

  defp failed_build(c, missing, now) do
    Enum.find_value(missing, fn slug ->
      case queue_rows(c, slug) do
        [%{status: :failed, error_message: msg} | _] ->
          "#{slug} build failed: #{msg}"

        [%{status: :done, finished_at: at} | _] when not is_nil(at) ->
          if DateTime.diff(now, at) > @unverified_grace_s,
            do: "#{slug} built without a verified tag (is the builder older than this release channel?)"

        _ ->
          nil
      end
    end)
  end

  # --- approval ----------------------------------------------------------------------

  defp raise_gate(c, now) do
    attrs = %{
      trigger_type: @trigger_type,
      trigger_id: "release/#{c.version}/approval",
      scope_key: "release_channel",
      tool_name: "apply_release",
      proposed_action:
        "Apply platform release #{c.version}: " <>
          Enum.map_join(Poller.platform(), " → ", fn slug ->
            "#{slug} #{short(c.artifacts[slug])}"
          end) <>
          ". Each project is repinned only after the previous one converged; a failure pauses the channel.",
      diagnosis:
        "Signed tag #{c.version} verified and built on this installation." <>
          if(c.breaking_migrations,
            do:
              " The tag declares breaking migrations: the previous release cannot run on the migrated database, so a rollback needs a database restore.",
            else: ""
          ),
      tool_args: %{
        "version" => c.version,
        "artifacts" => c.artifacts,
        "breaking_migrations" => c.breaking_migrations
      },
      memory_refs: []
    }

    case existing_proposal(attrs.trigger_id) || author(attrs) do
      %AgentActionProposal{} = p ->
        record(
          c,
          %{state: :awaiting_approval, approval_proposal_id: p.id},
          now,
          "approval_requested",
          "proposal #{p.id}"
        )

      other ->
        stop(c, :failed, "could not raise the approval: #{inspect(other)}", now)
    end
  end

  defp author(attrs) do
    case Proposals.author(attrs, nil) do
      {:ok, p} -> p
      other -> other
    end
  end

  defp existing_proposal(trigger_id) do
    AgentActionProposal
    |> Ash.Query.filter(trigger_type == @trigger_type and trigger_id == ^trigger_id)
    |> Ash.read_one!(authorize?: false)
  end

  # Only a person's approval opens the gate; a policy auto-approval never does.
  defp gate(nil), do: {:closed, "no approval proposal"}

  defp gate(id) do
    case AgentActionProposal.get(id, authorize?: false) do
      {:ok, %{status: s, approved_by_email: by}} when s in [:approved, :executed] ->
        if is_binary(by) and by != "" and by != AutoApprove.approver(),
          do: :open,
          else: {:closed, "approved by policy, not by a person"}

      {:ok, %{status: s}} when s in [:awaiting_approval, :draft] ->
        :waiting

      {:ok, %{status: s, approval_reason: why}} ->
        {:closed, "approval #{s}: #{why}"}

      _ ->
        {:closed, "approval proposal #{id} vanished"}
    end
  end

  defp notify_once(c, now) do
    if Enum.any?(c.events, &(&1["event"] == "notified")) do
      c
    else
      file_finding(
        c,
        "notified",
        "Platform release #{c.version} is built and verified",
        "The release channel is in notify mode, so nothing was applied. Switch the mode to approve " <>
          "or auto, or repin the projects by hand.",
        "info"
      )

      record(c, %{}, now, "notified", "notify mode: nothing applied")
    end
  end

  # --- bookkeeping ----------------------------------------------------------------

  defp stop(c, state, reason, now, opts \\ []) do
    Logger.warning("ReleaseChannel: #{c.version} #{state}: #{reason}")

    if Keyword.get(opts, :pause, false) do
      ReleaseChannel.pause(ReleaseChannel.get(), "#{c.version}: #{reason}", authorize?: false)
    end

    file_finding(
      c,
      to_string(state),
      "Platform release #{c.version} #{humanize(state)}",
      reason <>
        if(Keyword.get(opts, :pause, false),
          do: ". The release channel is paused until an operator resumes it.",
          else: ""
        ),
      "critical"
    )

    record(c, %{state: state, error: reason, finished_at: now}, now, to_string(state), reason)
  end

  defp humanize(:rolled_back), do: "was rolled back"
  defp humanize(state), do: "#{state}"

  defp put_step(c, slug, state, now, detail) do
    steps = Map.put(c.steps, slug, %{"state" => state, "at" => iso(now)})
    record(c, %{steps: steps}, now, "#{slug}_#{state}", detail)
  end

  defp record(c, changes, now, event, detail) do
    events = c.events ++ [%{"at" => iso(now), "event" => event, "detail" => detail}]
    ReleaseCandidate.record!(c, Map.put(changes, :events, events), authorize?: false)
  end

  defp file_finding(c, event, title, summary, severity) do
    OpsCenter.Domain.AgentFindingFile
    |> Ash.ActionInput.for_action(:file, %{
      trigger_type: @trigger_type,
      trigger_id: "release/#{c.version}/#{event}",
      title: title,
      summary: summary,
      recommended_action:
        "Read the release's events (release_channel_status). Resume the channel once the cause is understood.",
      severity: severity
    })
    |> Ash.run_action(authorize?: false)
  rescue
    e -> Logger.warning("ReleaseChannel: finding not filed: #{Exception.message(e)}")
  end

  # A release that is rolling out keeps the tick until it ends: a newer one
  # must never strand it half-applied.
  defp open_candidate do
    open =
      ReleaseCandidate
      |> Ash.Query.filter(state in ^ReleaseCandidate.open_states())
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.read!(authorize?: false)

    Enum.find(open, &(&1.state == :rolling_out)) || List.first(open)
  end

  @doc "Is a release rolling out right now? The poller finds nothing new meanwhile."
  def rolling_out? do
    ReleaseCandidate
    |> Ash.Query.filter(state == :rolling_out)
    |> Ash.exists?(authorize?: false)
  end

  @doc """
  On resume: the newest release, if it failed, goes back to `discovered` and
  is tried again. A rolled-back or rejected one is not: it needs a newer tag
  (or a repin by hand).
  """
  def reopen_failed(now \\ DateTime.utc_now()) do
    ReleaseCandidate
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> case do
      [%{state: :failed} = c] ->
        record(
          c,
          %{state: :discovered, steps: %{}, artifacts: %{}, error: nil, finished_at: nil},
          now,
          "reopened",
          "channel resumed: trying #{c.version} again"
        )

      _ ->
        nil
    end
  end

  defp project!(slug) do
    Project
    |> Ash.Query.filter(slug == ^slug and system == true)
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil -> raise "platform project #{slug} not found"
      p -> p
    end
  end

  defp intent!(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
  end

  defp iso(dt), do: DateTime.to_iso8601(dt)

  defp parse_ts(s) do
    {:ok, dt, _} = DateTime.from_iso8601(s)
    dt
  end

  defp short(nil), do: "?"
  defp short(hash), do: String.slice(hash, 0, 12)
end

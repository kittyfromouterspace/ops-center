defmodule OpsCenter.PendingUpdates do
  @moduledoc """
  B-5112: what is about to change on a project, and why it waits.

  A project can be converged with its intent and still have an update coming:

    * **release**: an open platform release (`:awaiting_approval` or
      `:rolling_out`) has an artifact for it and its step is not done. The
      rollout repins one platform project at a time
      (`ReleaseChannel.Poller.platform/0` order), so the later ones keep
      their old intent, and read converged, until it is their turn;
    * **github**: the branch head (`ProjectGitState`) is ahead of the intent's
      `desired_source_ref`. Not for a version-pinned intent, which does not
      follow the branch, and not when the head was read before the desired
      version was set (a stale read, not a new commit);
    * **hold**: a replica is behind its intent and the reconciler's latest
      decision for it is a hold that lifts by itself (`@holds`).

  A hold is attached to a release or GitHub pending too. Where the
  reconciler's own rule gives an end time (`Reconciler.max_swap_interval_seconds/1`,
  `Reconciler.deploy_coalesce_seconds/1`), the hold carries `until`.

  `compute/2` is pure (plain maps in, `%{project_id => pending}` out);
  `load/1` reads its inputs.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectGitState
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.ReleaseChannel.Poller

  require Ash.Query

  @release_states [:awaiting_approval, :rolling_out]
  @holds [:await_swap_ratelimit, :await_deploy_settle, :await_build_quiesce, :await_peer_serving]
  @decision_limit 500

  @type hold :: %{decision: atom(), until: DateTime.t() | nil}
  @type pending :: %{
          required(:kind) => :release | :github | :hold,
          required(:label) => String.t(),
          required(:hold) => hold() | nil,
          optional(:version) => String.t(),
          optional(:step) => :awaiting_approval | :starting | :applied | {:waiting_for, String.t()},
          optional(:sha) => String.t()
        }

  @doc "The hold decisions that release by themselves."
  def holds, do: @holds

  @doc """
  Read the inputs and compute. `opts`: `actor:` (actor-scoped reads, crash-proof)
  or `authorize?: false` (the MCP path, whose rows are scoped afterwards).
  """
  @spec load(keyword()) :: %{optional(term()) => pending()}
  def load(opts) do
    read = fn query -> safe(SafeRead.read(query, opts)) end

    compute(
      %{
        projects: read.(Project),
        intents: read.(ProjectIntent),
        replicas: read.(ReplicaState),
        decisions: read.(recent_decisions_query()),
        release: open_release(read),
        git_states: read.(ProjectGitState)
      },
      DateTime.utc_now()
    )
  end

  @doc "The latest reconciler decisions, newest first (what `compute/2` takes)."
  def recent_decisions_query do
    ReconcilerDecision
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(@decision_limit)
  end

  @doc "The open release a person or the rollout is acting on, if any."
  def open_release(read) do
    ReleaseCandidate
    |> Ash.Query.filter(state in ^@release_states)
    |> Ash.Query.sort(inserted_at: :desc)
    |> read.()
    |> then(fn open -> Enum.find(open, &(&1.state == :rolling_out)) || List.first(open) end)
  end

  @doc "Compute the pending updates per project id (pure)."
  @spec compute(map(), DateTime.t()) :: %{optional(term()) => pending()}
  def compute(input, _now) do
    intents = Map.new(input.intents, &{&1.project_id, &1})
    git = Map.new(input.git_states || [], &{&1.project_id, &1})
    replicas = Enum.group_by(input.replicas, & &1.project_id)
    latest = latest_decisions(input.decisions || [])
    release = live_release(input.release)

    Enum.reduce(input.projects, %{}, fn project, acc ->
      intent = Map.get(intents, project.id)
      hold = intent && hold(intent, Map.get(replicas, project.id, []), latest)

      pending =
        release_pending(release, project.slug, hold) ||
          github_pending(intent, Map.get(git, project.id), hold) ||
          hold_pending(hold)

      if pending, do: Map.put(acc, project.id, pending), else: acc
    end)
  end

  # ── release ──────────────────────────────────────────────────────────────

  defp live_release(%{state: state} = release) when state in @release_states, do: release
  defp live_release(_), do: nil

  defp release_pending(nil, _slug, _hold), do: nil

  defp release_pending(release, slug, hold) do
    if Map.has_key?(release.artifacts || %{}, slug) and step_state(release, slug) != "done" do
      step = step(release, slug)

      %{
        kind: :release,
        version: release.version,
        step: step,
        hold: hold,
        label: with_hold(release_label(release.version, step), hold)
      }
    end
  end

  defp step(%{state: :awaiting_approval}, _slug), do: :awaiting_approval

  defp step(release, slug) do
    blocker =
      Poller.platform()
      |> Enum.take_while(&(&1 != slug))
      |> Enum.find(&(Map.has_key?(release.artifacts, &1) and step_state(release, &1) != "done"))

    cond do
      blocker -> {:waiting_for, blocker}
      step_state(release, slug) == "applied" -> :applied
      true -> :starting
    end
  end

  defp step_state(release, slug), do: get_in(release.steps || %{}, [slug, "state"])

  defp release_label(v, :awaiting_approval), do: "release #{v} awaiting approval"
  defp release_label(v, {:waiting_for, slug}), do: "release #{v}: waiting for #{slug}"
  defp release_label(v, :starting), do: "release #{v} starting"
  defp release_label(v, :applied), do: "release #{v} rolling out"

  # ── GitHub ───────────────────────────────────────────────────────────────

  defp github_pending(nil, _git, _hold), do: nil
  defp github_pending(_intent, nil, _hold), do: nil

  defp github_pending(intent, git, hold) do
    if not Map.get(intent, :version_pinned, false) and is_binary(git.github_sha) and
         is_binary(intent.desired_source_ref) and git.github_sha != intent.desired_source_ref and
         fresh_read?(git, intent) do
      %{
        kind: :github,
        sha: git.github_sha,
        hold: hold,
        label: with_hold("GitHub ahead: #{String.slice(git.github_sha, 0, 7)}", hold)
      }
    end
  end

  # A head read before the current desired version was set says nothing
  # about whether the branch moved since.
  defp fresh_read?(%{checked_at: %DateTime{} = checked}, %{desired_version_set_at: %DateTime{} = set}),
    do: DateTime.after?(checked, set)

  defp fresh_read?(%{checked_at: %DateTime{}}, _intent), do: true
  defp fresh_read?(_git, _intent), do: false

  # ── holds ────────────────────────────────────────────────────────────────

  defp hold_pending(nil), do: nil
  defp hold_pending(hold), do: %{kind: :hold, hold: hold, label: with_hold("deploying", hold)}

  defp latest_decisions(decisions) do
    decisions
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
    |> Enum.reduce(%{}, fn d, acc -> Map.put_new(acc, {d.project_id, d.server_id}, d) end)
  end

  defp hold(intent, replicas, latest) do
    Enum.find_value(replicas, fn replica ->
      decision = Map.get(latest, {replica.project_id, replica.server_id})

      if (replica.observed_version != intent.desired_version and decision) &&
           decision.decision in @holds do
        %{decision: decision.decision, until: until(decision.decision, intent, replica)}
      end
    end)
  end

  defp until(:await_swap_ratelimit, intent, %{last_apply_attempted_at: %DateTime{} = at}),
    do: DateTime.shift(at, second: Reconciler.max_swap_interval_seconds(%{intent: intent}))

  defp until(:await_deploy_settle, %{desired_version_set_at: %DateTime{} = at} = intent, _replica),
    do: DateTime.shift(at, second: Reconciler.deploy_coalesce_seconds(%{intent: intent}))

  defp until(_decision, _intent, _replica), do: nil

  defp with_hold(label, nil), do: label
  defp with_hold(label, hold), do: label <> ", " <> hold_label(hold)

  @doc "One line for a hold: what it waits for and, when known, until when."
  @spec hold_label(hold()) :: String.t()
  def hold_label(%{decision: d, until: until}) do
    base =
      case d do
        :await_swap_ratelimit -> "rate-limited"
        :await_deploy_settle -> "settling"
        :await_build_quiesce -> "waiting for the running build"
        :await_peer_serving -> "waiting for a peer to serve"
      end

    if until, do: "#{base} until #{Calendar.strftime(until, "%H:%M")} UTC", else: base
  end

  @doc """
  The open release, one entry per platform project it carries, in rollout
  order: `%{version, state, steps: [%{slug, text}]}`, or nil with no open
  release. `pending` is `compute/2`'s result, `slug_to_id` maps slugs to ids.
  """
  @spec release_line(map() | nil, map(), map()) :: map() | nil
  def release_line(release, pending, slug_to_id) do
    case live_release(release) do
      nil ->
        nil

      release ->
        steps =
          for slug <- Poller.platform(), Map.has_key?(release.artifacts || %{}, slug) do
            %{
              slug: slug,
              text: step_text(release, Map.get(pending, Map.get(slug_to_id, slug)), slug)
            }
          end

        %{version: release.version, state: release.state, steps: steps}
    end
  end

  defp step_text(release, pending, slug) do
    cond do
      step_state(release, slug) == "done" ->
        "✓"

      pending == nil ->
        "pending"

      true ->
        step_word(pending.step) <>
          if(pending.hold, do: ", " <> hold_label(pending.hold), else: "")
    end
  end

  defp step_word(:awaiting_approval), do: "awaiting approval"
  defp step_word({:waiting_for, _}), do: "waiting"
  defp step_word(:starting), do: "starting"
  defp step_word(:applied), do: "rolling out"

  defp safe({:ok, list}), do: list
  defp safe(_), do: []
end

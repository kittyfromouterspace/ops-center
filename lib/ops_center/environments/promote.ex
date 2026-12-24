defmodule OpsCenter.Environments.Promote do
  @moduledoc """
  B-5262: promote a build test has run to live (B-5259 design).

    * `candidates/1`: test's ready builds that **converged** on test (a
      `swap_attempts` row with outcome `:converged`), newest first. A build
      that was only built, or only rolled back, is not offered.
    * `drift/1`: config keys and secret bindings test has and live lacks, and
      live bindings still inactive. Platform secrets are per project and don't
      count. A missing or inactive binding blocks a promote: the new build
      may read it.
    * `request/3` files one approval-only `promote_to_live` proposal, authored
      by Ops Center with the requester recorded (owner decision 2026-12-23,
      as for go live). A newer request replaces a waiting one.
    * `apply_approved/0`: for each proposal a **person** approved, copy the
      build row to live if it is not there yet and repin live's intent.
      Rolling back is promoting an older candidate.
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.ControlPlane.Changes.MirrorArtifactToDependents
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Environments.Plan

  require Ash.Query
  require Logger

  @tool "promote_to_live"
  @trigger_type "environments"

  @type candidate :: %{
          hash: String.t(),
          source_ref: String.t() | nil,
          release_tag: String.t() | nil,
          converged_at: DateTime.t(),
          live?: boolean()
        }

  @doc "The live project's linked test project, or an error message."
  @spec test_of(map()) :: {:ok, map()} | {:error, String.t()}
  def test_of(%{environment: :live, environment_of: of} = live) when is_binary(of) do
    case Project |> Ash.Query.filter(slug == ^of) |> Ash.read_one!(authorize?: false) do
      nil -> {:error, "#{live.slug}'s test project #{of} no longer exists"}
      test -> {:ok, test}
    end
  end

  def test_of(project), do: {:error, "#{project.slug} is not a live project linked to a test project"}

  @doc "Builds test has run, newest first, with live's current one marked."
  @spec candidates(map()) :: [candidate()]
  def candidates(live) do
    live = refresh(live)

    case test_of(live) do
      {:ok, test} -> candidates(test, desired_version(live))
      {:error, _} -> []
    end
  end

  defp candidates(test, live_version) do
    converged =
      SwapAttempt
      |> Ash.Query.filter(project_id == ^test.id and outcome == :converged)
      |> Ash.read!(authorize?: false)
      |> Enum.group_by(& &1.target_version, &(&1.ended_at || &1.started_at))
      |> Map.new(fn {v, ts} -> {v, Enum.max(ts, DateTime)} end)

    hashes = Map.keys(converged)

    BuildArtifact
    |> Ash.Query.filter(project_id == ^test.id and status == :ready and artifact_hash in ^hashes)
    |> Ash.read!(authorize?: false)
    |> Enum.map(fn a ->
      %{
        hash: a.artifact_hash,
        source_ref: a.source_ref,
        release_tag: a.release_tag,
        converged_at: Map.fetch!(converged, a.artifact_hash),
        live?: a.artifact_hash == live_version
      }
    end)
    |> Enum.sort_by(& &1.converged_at, {:desc, DateTime})
  end

  @doc "What test has that live lacks."
  @spec drift(map()) :: %{
          config_missing: [String.t()],
          bindings_missing: [String.t()],
          bindings_inactive: [String.t()],
          blocking?: boolean()
        }
  def drift(live) do
    live = refresh(live)

    case test_of(live) do
      {:ok, test} ->
        test_bound = app_bindings(test.slug)
        live_bound = app_bindings(live.slug)
        live_names = MapSet.new(live_bound, & &1.env_var_name)

        missing =
          for b <- test_bound, not MapSet.member?(live_names, b.env_var_name), do: b.env_var_name

        inactive = for b <- live_bound, not b.is_active, do: b.env_var_name
        config = Map.keys(test.config || %{}) -- Map.keys(live.config || %{})

        %{
          config_missing: Enum.sort(config),
          bindings_missing: Enum.sort(missing),
          bindings_inactive: Enum.sort(inactive),
          blocking?: missing != [] or inactive != []
        }

      {:error, _} ->
        %{config_missing: [], bindings_missing: [], bindings_inactive: [], blocking?: false}
    end
  end

  defp app_bindings(slug) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^slug)
    |> Ash.read!(authorize?: false)
    |> Enum.reject(&(&1.env_var_name in Plan.platform_secrets()))
  end

  @doc """
  File a promote for approval. `version` is a hash (or unique prefix) of a
  candidate, or nil for test's newest.
  """
  @spec request(map(), String.t() | nil, map()) ::
          {:ok, AgentActionProposal.t()} | {:error, String.t()}
  def request(live, version, requester) do
    live = refresh(live)

    with {:ok, test} <- test_of(live),
         {:ok, candidate} <- pick(candidates(test, desired_version(live)), version, test),
         :ok <- not_blocked(drift(live)) do
      supersede_pending(live)

      %{
        trigger_type: @trigger_type,
        trigger_id: "promote/#{live.slug}/#{candidate.hash}/#{System.unique_integer([:positive])}",
        scope_key: scope(live),
        tool_name: @tool,
        proposed_action:
          "Promote #{live.slug} to #{label(candidate)} (build #{short(candidate.hash)}, run on #{test.slug}).",
        diagnosis:
          "Requested by #{email(requester)}. #{test.slug} ran this build healthily " <>
            "(converged #{Calendar.strftime(candidate.converged_at, "%Y-%m-%d %H:%M")} UTC). " <>
            "Live runs #{short(desired_version(live)) || "nothing yet"}.",
        tool_args: %{
          "project" => live.slug,
          "test" => test.slug,
          "version" => candidate.hash,
          "requested_by" => email(requester)
        },
        memory_refs: []
      }
      |> Proposals.author(nil)
      |> case do
        {:ok, proposal} -> {:ok, proposal}
        {:error, error} -> {:error, "could not file the proposal: #{Exception.message(error)}"}
      end
    end
  end

  defp pick([], _version, test), do: {:error, "#{test.slug} has not run any build yet"}
  defp pick([newest | _], nil, _test), do: {:ok, newest}

  defp pick(candidates, version, test) do
    case Enum.filter(candidates, &String.starts_with?(&1.hash, String.trim(version))) do
      [one] ->
        {:ok, one}

      [] ->
        {:error, "#{test.slug} has not run build #{inspect(version)}: only builds test ran healthily can go live"}

      _ ->
        {:error, "build #{inspect(version)} is ambiguous; use a longer prefix"}
    end
  end

  defp not_blocked(%{blocking?: false}), do: :ok

  defp not_blocked(drift) do
    parts =
      Enum.filter(
        [
          drift.bindings_missing != [] &&
            "secrets live lacks: #{Enum.join(drift.bindings_missing, ", ")}",
          drift.bindings_inactive != [] &&
            "secrets not active on live: #{Enum.join(drift.bindings_inactive, ", ")}"
        ],
        &is_binary/1
      )

    {:error, "set these on live first: " <> Enum.join(parts, "; ")}
  end

  @doc "The newest promote of a live project still waiting or approved, or nil."
  @spec pending(String.t()) :: AgentActionProposal.t() | nil
  def pending(live_slug) do
    AgentActionProposal
    |> Ash.Query.filter(
      tool_name == @tool and scope_key == ^"promote/#{live_slug}" and
        status in [:awaiting_approval, :approved]
    )
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  # --- apply -------------------------------------------------------------------

  @doc "Apply every promote a person approved."
  @spec apply_approved() :: :ok
  def apply_approved do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and status == :approved)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&apply_one/1)
  end

  defp apply_one(%{approved_by_email: by} = proposal) do
    if is_binary(by) and by != "" and by != AutoApprove.approver() do
      run(proposal)
    else
      :ok
    end
  end

  defp run(%{tool_args: %{"project" => slug, "test" => test_slug, "version" => hash}} = proposal) do
    key = "promote_to_live:#{proposal.id}"

    result =
      with {:ok, live} <- fetch(slug),
           {:ok, test} <- fetch(test_slug),
           {:ok, artifact} <- ready_on(test, hash),
           {:ok, mirrored} <- ensure_on_live(live, test, artifact),
           {:ok, _} <- repin(live, mirrored) do
        {:ok, "promoted #{slug} to #{short(hash)}; the reconciler converges it"}
      end

    case result do
      {:ok, outcome} ->
        Logger.info("Promote: #{outcome}")
        AgentActionProposal.mark_executed(proposal, key, outcome, authorize?: false)

      {:error, reason} ->
        Logger.warning("Promote: proposal #{proposal.id} failed: #{reason}")
        AgentActionProposal.mark_failed(proposal, key, reason, authorize?: false)
    end
  end

  defp run(proposal) do
    AgentActionProposal.mark_failed(
      proposal,
      "promote_to_live:#{proposal.id}",
      "malformed tool_args",
      authorize?: false
    )
  end

  defp fetch(slug) do
    case Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false) do
      nil -> {:error, "no project #{slug}"}
      project -> {:ok, project}
    end
  end

  defp ready_on(project, hash) do
    case BuildArtifact.for_hash(project.id, hash, authorize?: false, not_found_error?: false) do
      {:ok, %{status: :ready} = a} -> {:ok, a}
      _ -> {:error, "build #{short(hash)} is no longer ready on #{project.slug}"}
    end
  end

  defp ensure_on_live(live, test, artifact) do
    MirrorArtifactToDependents.mirror_to(live, test, artifact)
    ready_on(live, artifact.artifact_hash)
  end

  defp repin(live, artifact) do
    attrs = %{
      desired_version: artifact.artifact_hash,
      source_ref: artifact.source_ref,
      desired_version_set_at: DateTime.utc_now()
    }

    case_result =
      case intent(live) do
        nil ->
          ProjectIntent
          |> Ash.Changeset.for_create(
            :create,
            Map.merge(attrs, %{project_id: live.id, version_pinned: true}),
            authorize?: false
          )
          |> Ash.create()

        intent ->
          intent |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()
      end

    case case_result do
      {:ok, intent} -> {:ok, intent}
      {:error, e} -> {:error, "could not repin #{live.slug}: #{Exception.message(e)}"}
    end
  end

  # --- helpers -----------------------------------------------------------------

  # Callers may hold a copy from before the pair was linked.
  defp refresh(%Project{id: id}), do: Ash.get!(Project, id, authorize?: false)

  defp supersede_pending(live) do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and scope_key == ^scope(live) and status == :awaiting_approval)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&AgentActionProposal.reject(&1, "superseded by a newer request", authorize?: false))
  end

  defp scope(live), do: "promote/#{live.slug}"

  defp intent(project),
    do: ProjectIntent |> Ash.Query.filter(project_id == ^project.id) |> Ash.read_one!(authorize?: false)

  defp desired_version(project) do
    case intent(project) do
      %{desired_version: v} -> v
      nil -> nil
    end
  end

  defp label(%{release_tag: tag}) when is_binary(tag), do: tag
  defp label(%{hash: hash}), do: short(hash)

  defp short(nil), do: nil
  defp short(hash), do: String.slice(hash, 0, 12)

  defp email(%{email: e}), do: to_string(e)
  defp email(_), do: "unknown"
end

defmodule OpsCenter.ControlPlane.LatestTag do
  @moduledoc """
  B-5140: a project whose `branch` is `"latest"` follows the newest release
  tag of its repo (`vX.Y.Z` and `vX.Y.Z-rc.N`; a final release sorts above
  its release candidates).

    * **poll**: list the repo's tags (`Lister`), pick the newest. If the
      intent does not target its commit yet, pin the intent and queue the
      build through `BuildIntake.record_push/3`, as a push would.
    * **hold**: the intent is pinned, so neither the DB promote trigger nor
      `PromoteIntentOnReadyArtifact` moves `desired_version`. That change
      calls `hold/2`, which raises one approval-only `apply_tag` proposal for
      the ready artifact and rejects an older pending one as superseded.
    * **apply**: an `apply_tag` proposal approved by a person (never by a
      policy auto-approval) repins the intent to its artifact and is marked
      executed. A rejected one leaves the running version; the intent already
      targets that commit, so the same tag is not queued again.

  `run/0` (every 2 minutes, `LatestTagWorker`) polls every `latest` project
  and applies approved proposals. Platform (system) projects and
  `drain_when_idle` projects never follow `latest`: their versions move by
  other rules (the release channel; the idle-gated auto-advance).
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.ControlPlane.BuildIntake
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.ReleaseChannel.Versions

  require Ash.Query
  require Logger

  @ref "latest"
  @tool "apply_tag"
  @trigger_type "latest_tag"

  @doc "The branch value that follows the newest release tag."
  def ref, do: @ref

  @doc "Does this project follow `latest` (and may it)?"
  @spec follows?(map()) :: boolean()
  def follows?(%{branch: @ref} = project), do: refusal(project) == nil
  def follows?(_), do: false

  defp refusal(%{system: true}), do: "a platform project moves only by the release channel"

  defp refusal(%{rollout_strategy: :drain_when_idle}), do: "a drain_when_idle project auto-advances to every ready build"

  defp refusal(_), do: nil

  @doc "Poll every `latest` project, then apply approved tags."
  @spec run() :: :ok
  def run do
    Project
    |> Ash.Query.filter(branch == ^@ref and not is_nil(repo))
    |> Ash.read!(authorize?: false)
    |> Enum.each(fn project ->
      case refusal(project) do
        nil -> poll(project)
        why -> Logger.warning("LatestTag: #{project.slug} tracks latest, ignored: #{why}")
      end
    end)

    apply_approved()
  end

  # --- poll -------------------------------------------------------------------

  @doc """
  Look for a newer release tag of one project. `{:queued, tag}` when a build
  was queued, `:current` when the intent already targets the newest tag,
  `:no_tags` or `{:error, reason}` otherwise.
  """
  def poll(project) do
    with {:ok, tags} <- lister().list(project),
         {tag, commit} <- newest(tags) || :no_tags do
      intent = fetch_intent(project.id)

      if intent && intent.desired_source_ref == commit do
        :current
      else
        queue(project, tag, commit)
      end
    else
      :no_tags ->
        :no_tags

      {:error, reason} = error ->
        Logger.warning("LatestTag: #{project.slug}: listing tags failed: #{inspect(reason)}")
        error
    end
  end

  defp queue(project, tag, commit) do
    with :ok <- BuildIntake.upsert_intent(project, commit, tag),
         :ok <- pin(project.id),
         :ok <- BuildIntake.enqueue_build(project, commit, tag) do
      Logger.info("LatestTag: #{project.slug} → #{tag} (#{String.slice(commit, 0, 12)}): build queued")

      {:queued, tag}
    else
      _ -> {:error, "could not queue #{tag} for #{project.slug}"}
    end
  end

  defp pin(project_id) do
    case fetch_intent(project_id) do
      %{version_pinned: true} ->
        :ok

      %ProjectIntent{} = intent ->
        case intent
             |> Ash.Changeset.for_update(:update, %{version_pinned: true}, authorize?: false)
             |> Ash.update() do
          {:ok, _} -> :ok
          error -> error
        end

      nil ->
        {:error, :no_intent}
    end
  end

  @doc "The newest release tag in `%{tag => commit}`, as `{tag, commit}`, or nil."
  @spec newest(map()) :: {String.t(), String.t()} | nil
  def newest(tags) do
    tags
    |> Enum.flat_map(fn {tag, commit} ->
      case Versions.parse(tag) do
        {:ok, version} -> [{version, tag, commit}]
        :error -> []
      end
    end)
    |> Enum.max(fn {a, _, _}, {b, _, _} -> Version.compare(a, b) != :lt end, fn -> nil end)
    |> case do
      nil -> nil
      {_, tag, commit} -> {tag, commit}
    end
  end

  @doc """
  `git ls-remote --tags` output as `%{tag => commit}`. An annotated tag's
  peeled line (`refs/tags/v1^{}`) names the commit and wins over the tag
  object's own id.
  """
  @spec parse_ls_remote(String.t()) :: %{String.t() => String.t()}
  def parse_ls_remote(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "\t") do
        [sha, "refs/tags/" <> name] ->
          case String.split(name, "^{}") do
            [tag, ""] -> Map.put(acc, tag, sha)
            [tag] -> Map.put_new(acc, tag, sha)
            _ -> acc
          end

        _ ->
          acc
      end
    end)
  end

  @doc """
  The repo as an SSH URL on github.com (a deploy-key alias host such as
  `github-app` is read as github.com), or nil for an https repo.
  """
  @spec ssh_url(String.t()) :: String.t() | nil
  def ssh_url(repo) do
    case Regex.run(~r/\Agit@github(?:-[^:]+|\.com):(.+)\z/, repo) do
      [_, path] -> "git@github.com:" <> path
      _ -> nil
    end
  end

  defp lister, do: Application.get_env(:ops_center, :latest_tag_lister, __MODULE__.GitLsRemote)

  # --- hold -------------------------------------------------------------------

  @doc """
  Called by `PromoteIntentOnReadyArtifact` for a ready artifact of a
  `latest` project whose intent targets it: raise the approval instead of
  promoting. Returns `:awaiting_approval`.
  """
  def hold(intent, artifact) do
    project = Ash.get!(Project, intent.project_id, authorize?: false)
    tag = intent.source_branch || "(unknown tag)"
    trigger_id = "latest/#{project.slug}/#{artifact.artifact_hash}"

    existing =
      AgentActionProposal
      |> Ash.Query.filter(trigger_type == @trigger_type and trigger_id == ^trigger_id)
      |> Ash.read_one!(authorize?: false)

    if !existing do
      supersede_pending(project, tag)

      %{
        trigger_type: @trigger_type,
        trigger_id: trigger_id,
        scope_key: scope(project),
        tool_name: @tool,
        proposed_action:
          "Deploy #{project.slug} #{tag} (artifact #{String.slice(artifact.artifact_hash, 0, 12)}, " <>
            "commit #{String.slice(artifact.source_ref || "", 0, 12)}).",
        diagnosis:
          "#{project.slug} follows the newest release tag. #{tag} is built and ready; " <>
            "it goes live once a person approves this.",
        tool_args: %{
          "project" => project.slug,
          "tag" => tag,
          "version" => artifact.artifact_hash,
          "commit" => artifact.source_ref
        },
        memory_refs: []
      }
      |> Proposals.author(nil)
      |> case do
        {:ok, _} ->
          Logger.info("LatestTag: #{project.slug} #{tag} ready, approval requested")

        error ->
          Logger.warning("LatestTag: #{project.slug}: approval not raised: #{inspect(error)}")
      end
    end

    :awaiting_approval
  end

  defp supersede_pending(project, tag) do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and scope_key == ^scope(project) and status == :awaiting_approval)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&AgentActionProposal.reject(&1, "superseded by #{tag}", authorize?: false))
  end

  defp scope(project), do: "latest/#{project.slug}"

  # --- apply ------------------------------------------------------------------

  defp apply_approved do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and status == :approved)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&apply_one/1)
  end

  # Only a person's approval deploys; a policy auto-approval never does.
  defp apply_one(%{approved_by_email: by} = proposal) do
    if is_binary(by) and by != "" and by != AutoApprove.approver() do
      repin(proposal)
    else
      :ok
    end
  end

  defp repin(%{tool_args: %{"project" => slug, "version" => hash, "tag" => tag}} = proposal) do
    with %Project{} = project <-
           Ash.read_one!(Ash.Query.filter(Project, slug == ^slug), authorize?: false),
         %ProjectIntent{} = intent <- fetch_intent(project.id),
         %BuildArtifact{} = artifact <- ready_artifact(project.id, hash),
         {:ok, _} <-
           intent
           |> Ash.Changeset.for_update(
             :update,
             %{
               desired_version: artifact.artifact_hash,
               source_ref: artifact.source_ref,
               desired_version_set_at: DateTime.utc_now()
             },
             authorize?: false
           )
           |> Ash.update() do
      Logger.info("LatestTag: #{slug} repinned to #{tag} (#{String.slice(hash, 0, 12)}) after approval")

      mark(proposal, "deployed #{slug} #{tag} (#{String.slice(hash, 0, 12)})")
    else
      other ->
        Logger.warning("LatestTag: #{slug} #{tag} approved but not applied: #{inspect(other)}")
    end
  end

  defp mark(proposal, outcome) do
    AgentActionProposal.mark_executed(proposal, "latest_tag:#{proposal.id}", outcome, authorize?: false)
  end

  defp ready_artifact(project_id, hash) do
    BuildArtifact
    |> Ash.Query.filter(project_id == ^project_id and artifact_hash == ^hash and status == :ready)
    |> Ash.read_one!(authorize?: false)
  end

  defp fetch_intent(project_id) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.read_one!(authorize?: false)
  end

  defmodule GitLsRemote do
    @moduledoc """
    Lists a repo's tags with `git ls-remote --tags`. An SSH repo is reached
    with the project's deploy key (the build agent's `DEPLOY_KEY_<SLUG>`
    binding) and GitHub's pinned host keys, so no GitHub token is needed.
    """

    alias OpsCenter.ControlPlane.LatestTag
    alias OpsCenter.Domain.ContainerBinding
    alias OpsCenter.Domain.Secret
    alias OpsCenter.Infrastructure.GitHubProvisioner

    require Ash.Query

    @timeout 30_000

    # GitHub's published SSH host keys (docs.github.com, "GitHub's SSH key
    # fingerprints"), the same pin the build agent uses.
    @known_hosts """
    github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
    github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
    github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=
    """

    def list(project) do
      case LatestTag.ssh_url(project.repo) do
        nil -> ls_remote(project.repo, [])
        url -> with {:ok, key} <- deploy_key(project), do: with_key(key, &ls_remote(url, &1))
      end
    end

    defp deploy_key(project) do
      env = GitHubProvisioner.build_agent_deploy_key_env(project.slug)

      with %{secret_service: service, secret_key: key} <-
             ContainerBinding
             |> Ash.Query.filter(env_var_name == ^env)
             |> Ash.read!(authorize?: false)
             |> List.first(),
           {:ok, %{encrypted_value: enc}} when not is_nil(enc) <-
             Secret.get_by_service_and_key(service, key,
               authorize?: false,
               not_found_error?: false
             ) do
        {:ok, OpsCenter.Vault.decrypt!(enc)}
      else
        _ -> {:error, "no deploy key (#{env}) for #{project.slug}"}
      end
    end

    # The key and pinned host keys live in a private temp dir for the one
    # call; the key file is 0600 before it holds the key. Every path is
    # System.tmp_dir!/0 plus a generated name: nothing from outside reaches it.
    # sobelow_skip ["Traversal.FileModule"]
    defp with_key(key, fun) do
      dir = Path.join(System.tmp_dir!(), "latest-tag-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      key_file = Path.join(dir, "key")
      hosts = Path.join(dir, "known_hosts")

      try do
        File.write!(key_file, "")
        File.chmod!(key_file, 0o600)
        File.write!(key_file, String.trim_trailing(key) <> "\n")
        File.write!(hosts, @known_hosts)

        fun.([
          {"GIT_SSH_COMMAND",
           "ssh -i #{key_file} -o IdentitiesOnly=yes -o BatchMode=yes " <>
             "-o StrictHostKeyChecking=yes -o UserKnownHostsFile=#{hosts}"}
        ])
      after
        File.rm_rf(dir)
      end
    end

    defp ls_remote(url, env) do
      task =
        Task.async(fn ->
          System.cmd("git", ["ls-remote", "--tags", url],
            env: [{"GIT_TERMINAL_PROMPT", "0"} | env],
            stderr_to_stdout: true
          )
        end)

      case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, {out, 0}} ->
          {:ok, LatestTag.parse_ls_remote(out)}

        {:ok, {out, code}} ->
          {:error, "git ls-remote exited #{code}: #{String.slice(out, 0, 300)}"}

        nil ->
          {:error, "git ls-remote timed out"}
      end
    rescue
      e -> {:error, Exception.message(e)}
    end
  end
end

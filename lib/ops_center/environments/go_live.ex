defmodule OpsCenter.Environments.GoLive do
  @moduledoc """
  B-5261: going live (and adding a test environment) through /approvals.

    * **request**: `request/2` checks a `Plan` and files one approval-only
      `go_live` proposal. Ops Center authors it and records the requester in
      `tool_args`, so the requester may approve it (owner decision
      2026-12-23). A newer request for the same project supersedes a pending
      one. Nothing is created before approval.
    * **apply**: `apply_approved/0` (every minute, `GoLiveWorker`) runs each
      `go_live` proposal a **person** approved (never a policy auto-approval):
      `execute/1` creates the project with its config and staged bindings and
      links the pair. It is idempotent, so a failed run can be retried.
      Provisioning stays a separate, break-glass step on the new project's
      mission page, as for every project.
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Environments
  alias OpsCenter.Environments.Plan

  require Ash.Query
  require Logger

  @tool "go_live"
  @trigger_type "environments"

  @doc "The active bindings of a project, as the plan needs them."
  @spec bindings(String.t()) :: [map()]
  def bindings(slug) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^slug)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&Map.take(&1, [:env_var_name, :secret_service, :secret_key, :is_active]))
  end

  @doc "`{problems, warnings}` for a plan against the current fleet."
  @spec check(Plan.t()) :: {[String.t()], [String.t()]}
  def check(%Plan{} = plan) do
    slugs = Project |> Ash.read!(authorize?: false) |> Enum.map(& &1.slug)

    served =
      case Project
           |> Ash.Query.filter(slug == ^plan.source_slug)
           |> Ash.read_one!(authorize?: false) do
        nil -> []
        source -> Enum.reject([source.domain | source.domains || []], &is_nil/1)
      end

    Plan.check(plan, existing_slugs: slugs, test_domains: served)
  end

  @doc "File a plan for approval. `{:ok, proposal}` or `{:error, message}`."
  @spec request(Plan.t(), map()) :: {:ok, AgentActionProposal.t()} | {:error, String.t()}
  def request(%Plan{} = plan, requester) do
    case check(plan) do
      {[], warnings} ->
        supersede_pending(plan)

        %{
          trigger_type: @trigger_type,
          trigger_id: "#{plan.kind}/#{plan.source_slug}/#{plan.slug}/#{System.unique_integer([:positive])}",
          scope_key: scope(plan),
          tool_name: @tool,
          proposed_action: action_text(plan),
          diagnosis: diagnosis(plan, warnings, requester),
          tool_args: %{"plan" => Plan.to_args(plan), "requested_by" => email(requester)},
          memory_refs: []
        }
        |> Proposals.author(nil)
        |> case do
          {:ok, proposal} -> {:ok, proposal}
          {:error, error} -> {:error, "could not file the proposal: #{Exception.message(error)}"}
        end

      {problems, _} ->
        {:error, Enum.join(problems, "; ")}
    end
  end

  @doc "The newest go_live proposal for a source project still waiting or approved, or nil."
  @spec pending(String.t()) :: AgentActionProposal.t() | nil
  def pending(source_slug) do
    AgentActionProposal
    |> Ash.Query.filter(
      tool_name == @tool and scope_key == ^"environments/#{source_slug}" and
        status in [:awaiting_approval, :approved]
    )
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  @doc "Apply every go_live proposal a person approved."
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

  defp run(proposal) do
    key = "go_live:#{proposal.id}"

    result =
      try do
        proposal.tool_args |> Map.fetch!("plan") |> Plan.from_args() |> execute()
      rescue
        e -> {:error, Exception.message(e)}
      end

    case result do
      {:ok, outcome} ->
        Logger.info("GoLive: #{outcome}")
        AgentActionProposal.mark_executed(proposal, key, outcome, authorize?: false)

      {:error, reason} ->
        Logger.warning("GoLive: proposal #{proposal.id} failed: #{reason}")
        AgentActionProposal.mark_failed(proposal, key, reason, authorize?: false)
    end
  end

  @doc """
  Create what the plan describes. Idempotent: an existing project of the
  plan's slug is reused (it must be the same environment), existing bindings
  are left as they are, and linking is idempotent.
  """
  @spec execute(Plan.t()) :: {:ok, String.t()} | {:error, String.t()}
  def execute(%Plan{} = plan) do
    with {:ok, project} <- ensure_project(plan),
         :ok <- ensure_bindings(plan),
         {:ok, _} <- link(plan) do
      staged = Enum.count(plan.bindings, &(&1.mode == :new))

      {:ok,
       "#{plan.kind}: #{project.slug} created and linked to #{plan.source_slug}; " <>
         "#{staged} secret(s) to set on Settings → Secrets (service #{plan.slug}); " <>
         "next: provision #{project.slug} inside a break-glass window"}
    end
  end

  # --- steps -------------------------------------------------------------------

  defp ensure_project(plan) do
    env = if plan.kind == :go_live, do: :live, else: :test

    case Project |> Ash.Query.filter(slug == ^plan.slug) |> Ash.read_one!(authorize?: false) do
      %{environment: ^env} = project ->
        {:ok, project}

      %{} ->
        {:error, "a project #{plan.slug} already exists and isn't the #{env} environment"}

      nil ->
        %{
          slug: plan.slug,
          name: plan.name,
          repo: plan.repo,
          branch: plan.branch,
          stack: plan.stack,
          port: plan.port,
          domain: plan.domain,
          domains: plan.domains,
          target_servers: plan.target_servers,
          memory_mb: plan.memory_mb,
          cpu_units: plan.cpu_units,
          config: plan.config,
          database_name: plan.slug,
          environment: env
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)
        |> Project.create(authorize?: false)
        |> case do
          {:ok, project} ->
            {:ok, project}

          {:error, error} ->
            {:error, "could not create #{plan.slug}: #{Exception.message(error)}"}
        end
    end
  end

  # New secrets are staged inactive until a person sets the value; a kept
  # shared service is active at once (its value already exists).
  defp ensure_bindings(plan) do
    existing = plan.slug |> bindings() |> MapSet.new(& &1.env_var_name)

    plan.bindings
    |> Enum.reject(&MapSet.member?(existing, &1.env_var_name))
    |> Enum.reduce_while(:ok, fn b, :ok ->
      ContainerBinding
      |> Ash.Changeset.for_create(:create, %{
        project_slug: plan.slug,
        env_var_name: b.env_var_name,
        secret_service: b.secret_service,
        secret_key: b.secret_key,
        is_active: b.mode == :shared,
        description:
          if(b.mode == :shared,
            do: "shared with #{plan.source_slug} (#{plan.kind}, B-5261)",
            else: "#{plan.kind} (B-5261): value pending, set on Settings → Secrets"
          )
      })
      |> Ash.create(authorize?: false)
      |> case do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, "binding #{b.env_var_name}: #{Exception.message(e)}"}}
      end
    end)
  end

  defp link(%{kind: :go_live} = plan), do: Environments.link(plan.source_slug, plan.slug)
  defp link(%{kind: :add_test} = plan), do: Environments.link(plan.slug, plan.source_slug)

  # --- proposal text -----------------------------------------------------------

  defp supersede_pending(plan) do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and scope_key == ^scope(plan) and status == :awaiting_approval)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&AgentActionProposal.reject(&1, "superseded by a newer request", authorize?: false))
  end

  defp scope(plan), do: "environments/#{plan.source_slug}"

  defp action_text(%{kind: :go_live} = p),
    do: "Go live: create #{p.slug} (#{p.domain}) as the live environment of #{p.source_slug}."

  defp action_text(%{kind: :add_test} = p),
    do: "Add test environment: create #{p.slug} (#{p.domain}) for #{p.source_slug}."

  defp diagnosis(plan, warnings, requester) do
    new = for b <- plan.bindings, b.mode == :new, do: b.env_var_name

    shared =
      for b <- plan.bindings, b.mode == :shared, do: "#{b.env_var_name} (#{b.secret_service})"

    [
      "Requested by #{email(requester)}.",
      "Servers: #{Enum.join(plan.target_servers, ", ")}; #{plan.memory_mb} MB, #{plan.cpu_units} vCPU.",
      "Domains: #{Enum.join([plan.domain | plan.domains], ", ")}.",
      "Config copied (#{map_size(plan.config)} keys); rewritten for the new domains: #{list(plan.rewritten_config)}.",
      "New secrets to set: #{list(new)}. Shared: #{list(shared)}.",
      "Database: empty; migrations run on first boot.",
      warnings != [] && "Warnings: #{Enum.join(warnings, "; ")}."
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp list([]), do: "none"
  defp list(items), do: Enum.join(items, ", ")

  defp email(%{email: e}), do: to_string(e)
  defp email(_), do: "unknown"
end

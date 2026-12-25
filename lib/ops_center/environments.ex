defmodule OpsCenter.Environments do
  @moduledoc """
  B-5260: test and live environments of one product (design: B-5259,
  `docs/plans/environments-design.md`).

  Both environments are full projects. A live project names its test project
  in `environment_of`, builds nothing itself (`artifact_source_slug` points at
  test) and keeps its version pinned, so it only moves when someone promotes a
  build test has run (B-5262). A live project may also stand alone.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Repo

  require Ash.Query
  require Logger

  @type pair :: %{test: Project.t() | nil, live: Project.t() | nil, single: Project.t() | nil}

  @doc """
  Link `test_slug` as the test environment of `live_slug`. Idempotent.
  Returns `{:ok, %{test: project, live: project}}` or `{:error, message}`.
  """
  @spec link(String.t(), String.t()) ::
          {:ok, %{test: Project.t(), live: Project.t()}} | {:error, String.t()}
  def link(same, same), do: {:error, "test and live can't be the same project (#{same})"}

  def link(test_slug, live_slug) do
    with {:ok, test} <- fetch(test_slug),
         {:ok, live} <- fetch(live_slug),
         :ok <- check_role(test, :test),
         :ok <- check_role(live, :live),
         :ok <- check_free(test, live),
         :ok <- check_source(live, test) do
      fn ->
        with {:ok, test} <- update(test, %{environment: :test}),
             {:ok, live} <-
               update(live, %{
                 environment: :live,
                 environment_of: test.slug,
                 artifact_source_slug: test.slug
               }),
             :ok <- pin(live) do
          Logger.info("Environments: linked test=#{test.slug} live=#{live.slug}")
          %{test: test, live: live}
        else
          {:error, message} -> Repo.rollback(message)
        end
      end
      |> Repo.transaction()
      |> tap(&resync_test/1)
    end
  end

  @doc """
  Remove the link of a live project to its test project, and test as its
  build source. Both keep their `environment`; live keeps its version pin.
  """
  @spec unlink(String.t()) ::
          {:ok, %{test: Project.t() | nil, live: Project.t()}} | {:error, String.t()}
  def unlink(live_slug) do
    with {:ok, live} <- fetch(live_slug),
         {:ok, test_slug} <- linked_test(live) do
      case update(live, %{environment_of: nil, artifact_source_slug: nil}) do
        {:ok, live} ->
          Logger.info("Environments: unlinked live=#{live.slug} from test=#{test_slug}")
          test = find(test_slug)
          resync_test({:ok, %{test: test}})
          {:ok, %{test: test, live: live}}

        error ->
          error
      end
    end
  end

  @doc """
  Both sides of a product, from either slug. A project with no environment
  comes back as `single`.
  """
  @spec pair(String.t()) :: {:ok, pair()} | {:error, :not_found}
  def pair(slug) do
    case find(slug) do
      nil ->
        {:error, :not_found}

      %{environment: :live, environment_of: nil} = live ->
        {:ok, %{test: nil, live: live, single: nil}}

      %{environment: :live, environment_of: of} = live ->
        {:ok, %{test: find(of), live: live, single: nil}}

      %{environment: :test} = test ->
        {:ok, %{test: test, live: live_of(test.slug), single: nil}}

      project ->
        {:ok, %{test: nil, live: nil, single: project}}
    end
  end

  @doc "The live project linked to a test slug, or nil."
  @spec live_of(String.t()) :: Project.t() | nil
  def live_of(test_slug) do
    Project |> Ash.Query.filter(environment_of == ^test_slug) |> Ash.read_one!(authorize?: false)
  end

  # --- helpers ---------------------------------------------------------------

  # B-64: the test project's env names its live twin (OPS_CENTER_ENV_PAIR).
  # link/2 updates test before live points at it, and unlink/1 updates only
  # live, so the test side's desired_config_hash is recomputed after commit.
  defp resync_test({:ok, %{test: %{id: id}}}) when is_binary(id),
    do: OpsCenter.ControlPlane.SyncIntent.sync_for_project(id)

  defp resync_test(_), do: :ok

  defp fetch(slug) do
    case find(slug) do
      nil -> {:error, "no project #{inspect(slug)}"}
      project -> {:ok, project}
    end
  end

  defp find(slug), do: Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)

  defp check_role(%{environment: env} = p, want) when env not in [nil, want],
    do: {:error, "#{p.slug} is already a #{env} project"}

  defp check_role(_p, _want), do: :ok

  defp check_free(test, live) do
    case live_of(test.slug) do
      nil ->
        :ok

      %{id: id} when id == live.id ->
        :ok

      other ->
        {:error, "#{test.slug} already has a live project (#{other.slug}); unlink it first"}
    end
  end

  defp check_source(%{artifact_source_slug: src} = live, test) when src not in [nil, test.slug],
    do: {:error, "#{live.slug} builds from #{src} (artifact_source_slug); clear that first"}

  defp check_source(_live, _test), do: :ok

  defp linked_test(%{environment: :live, environment_of: of}) when is_binary(of), do: {:ok, of}
  defp linked_test(p), do: {:error, "#{p.slug} is not a live project linked to a test project"}

  defp update(project, attrs) do
    project
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update()
    |> case do
      {:ok, project} -> {:ok, project}
      {:error, error} -> {:error, "#{project.slug}: #{message(error)}"}
    end
  end

  # Live only moves on a deliberate promote (B-5262).
  defp pin(project) do
    case ProjectIntent
         |> Ash.Query.filter(project_id == ^project.id)
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        ProjectIntent
        |> Ash.Changeset.for_create(:create, %{project_id: project.id, version_pinned: true}, authorize?: false)
        |> Ash.create()
        |> ok_or_message(project)

      {:ok, %{version_pinned: true}} ->
        :ok

      {:ok, intent} ->
        intent
        |> Ash.Changeset.for_update(:update, %{version_pinned: true}, authorize?: false)
        |> Ash.update()
        |> ok_or_message(project)

      {:error, error} ->
        {:error, "#{project.slug}: #{message(error)}"}
    end
  end

  defp ok_or_message({:ok, _}, _project), do: :ok

  defp ok_or_message({:error, error}, project),
    do: {:error, "#{project.slug}: could not pin its version: #{message(error)}"}

  defp message(%{errors: [_ | _] = errors}) do
    Enum.map_join(errors, "; ", fn
      %{field: field, message: msg} when not is_nil(field) and is_binary(msg) -> "#{field} #{msg}"
      error -> error |> Exception.message() |> String.split("\n") |> hd()
    end)
  end

  defp message(error), do: inspect(error)
end

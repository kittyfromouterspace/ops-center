defmodule OpsCenter.Domain.Project.Validations.EnvironmentLink do
  @moduledoc """
  B-5260: the rules for `environment` and `environment_of` (B-5259 design).

  - `environment_of` is only set on a `:live` project, names an existing
    `:test` project and never the project itself.
  - A test project has at most one live project (also a unique index).
  - A test project that a live project links to stays a test project.
  - B-57: `app_environment_name` is only set on a `:test` project and is a
    short lowercase name (it becomes APP_ENV).
  """

  use Ash.Resource.Validation

  alias OpsCenter.Domain.Project

  require Ash.Query

  @impl true
  def supports(_opts), do: [Ash.Changeset]

  @impl true
  def validate(changeset, _opts, _context) do
    env = Ash.Changeset.get_attribute(changeset, :environment)
    of = Ash.Changeset.get_attribute(changeset, :environment_of)
    slug = Ash.Changeset.get_attribute(changeset, :slug)

    name = Ash.Changeset.get_attribute(changeset, :app_environment_name)

    with :ok <- check_link(env, of, slug, changeset.data),
         :ok <- check_name(env, name),
         do: check_still_test(changeset, env)
  end

  @name ~r/\A[a-z][a-z0-9_-]{0,31}\z/

  defp check_name(_env, nil), do: :ok

  defp check_name(env, _name) when env != :test,
    do:
      {:error,
       field: :app_environment_name, message: "is only allowed on a test project (live and unset run as production)"}

  defp check_name(_env, name) do
    if is_binary(name) and Regex.match?(@name, name),
      do: :ok,
      else:
        {:error,
         field: :app_environment_name,
         message: "must be lowercase letters, digits, - or _, starting with a letter (max 32)"}
  end

  defp check_link(_env, nil, _slug, _data), do: :ok

  defp check_link(env, _of, _slug, _data) when env != :live,
    do: {:error, field: :environment_of, message: "is only allowed on a live project"}

  defp check_link(_env, of, of, _data), do: {:error, field: :environment_of, message: "can't name the project itself"}

  defp check_link(_env, of, _slug, data) do
    case find(of) do
      %{environment: :test} -> check_unique(of, data)
      %{} -> {:error, field: :environment_of, message: "#{of} is not a test project"}
      nil -> {:error, field: :environment_of, message: "no project #{of}"}
    end
  end

  defp check_unique(of, data) do
    own_id = Map.get(data, :id)

    Project
    |> Ash.Query.filter(environment_of == ^of)
    |> Ash.read!(authorize?: false)
    |> Enum.reject(&(&1.id == own_id))
    |> case do
      [] ->
        :ok

      [other | _] ->
        {:error, field: :environment_of, message: "#{of} already has a live project (#{other.slug})"}
    end
  end

  # A linked test project keeps environment :test.
  defp check_still_test(%{data: %{environment: :test, slug: slug}} = changeset, env)
       when env != :test and is_binary(slug) do
    if Ash.Changeset.changing_attribute?(changeset, :environment) and linked?(slug),
      do: {:error, field: :environment, message: "#{slug} has a live project; unlink it first"},
      else: :ok
  end

  defp check_still_test(_changeset, _env), do: :ok

  defp linked?(slug), do: Project |> Ash.Query.filter(environment_of == ^slug) |> Ash.exists?(authorize?: false)

  defp find(slug), do: Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)
end

defmodule OpsCenter.Anonymise do
  @moduledoc """
  B-5263: where a project's personal data lives, and whether every such
  column has an anonymisation rule (B-5259 design).

  `coverage_for/2` takes the rules of the build the project runs (the
  builder reports `.opscenter/anonymise.yml` with each build, and a mirrored
  build carries them to live) and checks them against the project's
  database schema: MySQL/MariaDB (B-5263) and Postgres (B-5302).
  """

  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Rules
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Infrastructure.DatabaseProvisioner
  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Infrastructure.PostgresRefresh

  require Ash.Query

  @type reason :: :no_version | :no_rules | :invalid_rules | :schema

  @doc """
  `{:ok, %{coverage, rules, version, digest}}`, or `{:error, reason, message}`
  saying what is missing. `schema:` overrides the schema reader (tests).
  """
  @spec coverage_for(map(), keyword()) :: {:ok, map()} | {:error, reason(), String.t()}
  def coverage_for(project, opts \\ []) do
    read_schema =
      Keyword.get_lazy(opts, :schema, fn ->
        # Test seam: the mission page tests swap the live schema reader.
        Application.get_env(:ops_center, :anonymise_schema_reader, &live_schema/1)
      end)

    with {:ok, running} <- running_rules(project),
         {:ok, columns} <- schema(read_schema, project) do
      {:ok, Map.put(running, :coverage, Coverage.check(columns, running.rules))}
    end
  end

  @doc """
  B-5264: the parsed rules of the build `project` runs, with that build's
  hash and the rules' digest, or `{:error, reason, message}`.
  """
  @spec running_rules(map()) :: {:ok, map()} | {:error, reason(), String.t()}
  def running_rules(project) do
    with {:ok, version} <- running_version(project),
         {:ok, text} <- rules_text(project, version),
         {:ok, rules} <- parse(text) do
      {:ok, %{rules: rules, version: version, digest: Rules.digest(text)}}
    end
  end

  defp running_version(project) do
    case ProjectIntent
         |> Ash.Query.filter(project_id == ^project.id)
         |> Ash.read_one!(authorize?: false) do
      %{desired_version: v} when is_binary(v) -> {:ok, v}
      _ -> {:error, :no_version, "#{project.slug} runs no build yet"}
    end
  end

  defp rules_text(project, version) do
    case BuildArtifact.for_hash(project.id, version, authorize?: false, not_found_error?: false) do
      {:ok, %{anonymise_rules: text}} when is_binary(text) ->
        {:ok, text}

      {:ok, %{}} ->
        {:error, :no_rules,
         "build #{String.slice(version, 0, 12)} has no .opscenter/anonymise.yml (or was built before the builder reported it)"}

      _ ->
        {:error, :no_rules, "build #{String.slice(version, 0, 12)} is not recorded for #{project.slug}"}
    end
  end

  defp parse(text) do
    case Rules.parse(text) do
      {:ok, rules} ->
        {:ok, rules}

      {:error, errors} ->
        {:error, :invalid_rules, ".opscenter/anonymise.yml: " <> Enum.join(errors, "; ")}
    end
  end

  defp schema(read, project) do
    case read.(project) do
      {:ok, columns} ->
        {:ok, columns}

      {:error, reason} ->
        {:error, :schema, "could not read the schema of #{project.slug}'s database: #{inspect(reason)}"}
    end
  end

  # The project's database: on its home data host (as provisioned) for
  # MySQL/MariaDB, on the Patroni leader for Postgres.
  defp live_schema(project) do
    with name when is_binary(name) <- project.database_name || {:error, :no_database_name} do
      case EnvBuilder.db_engine_of(project) do
        :mariadb ->
          with {:ok, server} <-
                 DatabaseProvisioner.home_server(project, MariaDBAdmin.writable_hosts()),
               do: MariaDBAdmin.columns(server, name)

        :postgresql ->
          with {:ok, server} <- PostgresRefresh.home_server(project),
               do: PostgresRefresh.columns(server, name)
      end
    end
  end
end

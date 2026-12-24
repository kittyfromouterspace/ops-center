defmodule OpsCenter.Environments.Refresh do
  @moduledoc """
  B-5264: refresh test's database from live, through anonymisation (B-5259
  design). A raw copy never reaches test: live's dump lands in a scratch
  database no app can reach, is anonymised and verified there, and only then
  replaces test's tables.

    * `request/2` files one approval-only `refresh_test_from_live` proposal
      (authored by Ops Center, requester recorded, as for go live). Refused
      up front when the pair isn't linked, shares one database, or the rules
      of live's build don't cover live's schema.
    * `apply_approved/1` runs each proposal a **person** approved.
    * `execute/3`, fail closed at every step:
      0. pick the driver by engine (`MariaDBRefresh`, or `PostgresRefresh`
         over SSH on the Patroni leader, B-5302); live and test must match;
      1. refuse views, routines, triggers and events (not swapped yet);
      2. dump live (MariaDB: from a replica when there is one) to a 0600
         file (Postgres: on the leader, never leaving it);
      3. load it into `<test db>__refresh_<n>` on test's data host;
      4. check coverage again against the schema just loaded, plan the SQL;
      5. apply it with a fresh random key, never stored;
      6. verify (no real address left, nothing email-shaped kept);
      7. swap: the tables in one RENAME TABLE (MariaDB), or rename the
         databases after ending test's sessions (Postgres);
      8. request test's migrations and recycle one test VM;
      9. drop the old tables, the scratch database and the dump.
      Any failure before the swap drops the scratch database; test keeps
      its data.
  """

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Anonymise
  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Sql
  alias OpsCenter.Anonymise.Verify
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Project
  # --- request -----------------------------------------------------------------
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Infrastructure.MariaDBRefresh
  alias OpsCenter.Infrastructure.PostgresRefresh

  require Ash.Query
  require Logger

  @tool "refresh_test_from_live"
  @trigger_type "environments"
  @db_name ~r/\A[A-Za-z0-9_]{1,40}\z/

  @doc "File a refresh of `project`'s test environment (either side of the pair)."
  @spec request(map(), map()) :: {:ok, AgentActionProposal.t()} | {:error, String.t()}
  def request(project, requester) do
    with {:ok, test, live} <- pair(project),
         :ok <- separate_databases(test, live),
         {:ok, %{coverage: coverage} = c} <- coverage(live),
         :ok <- covered(coverage) do
      supersede_pending(test)

      %{
        trigger_type: @trigger_type,
        trigger_id: "refresh/#{test.slug}/#{System.unique_integer([:positive])}",
        scope_key: scope(test),
        tool_name: @tool,
        proposed_action: "Refresh #{test.slug}'s database from #{live.slug}, anonymised.",
        diagnosis:
          "Requested by #{email(requester)}. Live runs build #{short(c.version)}; its rules " <>
            "(digest #{c.digest}) cover every personal column. #{test.slug}'s current data is replaced; " <>
            "test's migrations run afterwards.",
        tool_args: %{
          "test" => test.slug,
          "live" => live.slug,
          "version" => c.version,
          "digest" => c.digest,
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

  @doc "The newest refresh of a test project still waiting or approved, or nil."
  def pending(test_slug) do
    AgentActionProposal
    |> Ash.Query.filter(
      tool_name == @tool and scope_key == ^"refresh/#{test_slug}" and
        status in [:awaiting_approval, :approved]
    )
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  defp pair(project) do
    project = Ash.get!(Project, project.id, authorize?: false)

    case project do
      %{environment: :test} = test -> with_live(test)
      %{environment: :live, environment_of: of} = live when is_binary(of) -> with_test(live, of)
      p -> {:error, "#{p.slug} is not part of a linked test/live pair"}
    end
  end

  defp with_live(test) do
    case OpsCenter.Environments.live_of(test.slug) do
      nil -> {:error, "#{test.slug} has no linked live project"}
      live -> {:ok, test, live}
    end
  end

  defp with_test(live, of) do
    case Project |> Ash.Query.filter(slug == ^of) |> Ash.read_one!(authorize?: false) do
      nil -> {:error, "#{live.slug}'s test project #{of} no longer exists"}
      test -> {:ok, test, live}
    end
  end

  defp separate_databases(test, live) do
    cond do
      not valid_db?(test.database_name) or not valid_db?(live.database_name) ->
        {:error, "both projects need a database name of letters, digits and _ (max 40)"}

      # --- apply -------------------------------------------------------------------
      test.database_name == live.database_name ->
        {:error, "#{test.slug} and #{live.slug} use the same database; a refresh would overwrite live"}

      true ->
        :ok
    end
  end

  defp valid_db?(name), do: is_binary(name) and Regex.match?(@db_name, name)

  defp coverage(live) do
    case Anonymise.coverage_for(live) do
      {:ok, c} -> {:ok, c}
      {:error, _reason, message} -> {:error, message}
    end
  end

  defp covered(%{ok?: true}), do: :ok

  defp covered(c) do
    names = for x <- c.uncovered ++ c.refused, do: "#{x.table}.#{x.column}"
    {:error, "anonymisation rules don't cover: #{Enum.join(names, ", ")}"}
  end

  @doc "Run every refresh a person approved."
  @spec apply_approved(keyword()) :: :ok
  def apply_approved(opts \\ []) do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and status == :approved)
    |> Ash.read!(authorize?: false)
    |> Enum.each(fn %{approved_by_email: by} = proposal ->
      if is_binary(by) and by != "" and by != AutoApprove.approver(), do: run(proposal, opts)
    end)
  end

  defp run(%{tool_args: %{"test" => t, "live" => l}} = proposal, opts) do
    key = "refresh_test_from_live:#{proposal.id}"

    result =
      with {:ok, test} <- fetch(t),
           {:ok, live} <- fetch(l),
           :ok <- separate_databases(test, live) do
        execute(test, live, opts)
      end

    case result do
      {:ok, outcome} ->
        Logger.info("Refresh: #{outcome}")
        AgentActionProposal.mark_executed(proposal, key, outcome, authorize?: false)

      {:error, reason} ->
        Logger.warning("Refresh: proposal #{proposal.id} failed: #{reason}")
        AgentActionProposal.mark_failed(proposal, key, reason, authorize?: false)
    end
  end

  defp fetch(slug) do
    case Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false) do
      nil -> {:error, "no project #{slug}"}
      p -> {:ok, p}
    end
  end

  # --- execute -----------------------------------------------------------------

  # sobelow_skip ["Traversal.FileModule"]
  #
  # The dump path is System.tmp_dir!/0 plus a System.unique_integer/1; no
  # request or proposal field reaches it.
  @doc "Run the refresh now (the approval was checked by the caller)."
  @spec execute(map(), map(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def execute(test, live, opts \\ []) do
    db = Keyword.get_lazy(opts, :db, fn -> driver_for(test) end)
    n = System.unique_integer([:positive])
    scratch = "#{test.database_name}__refresh_#{n}"
    old = "#{test.database_name}__old_#{n}"
    path = Path.join(System.tmp_dir!(), "opscenter_refresh_#{n}.sql")

    with :ok <- same_engine(test, live),
         {:ok, rules} <- running_rules(live),
         {:ok, src} <- live |> db.source_server() |> named("source host"),
         {:ok, dst} <- test |> db.home_server() |> named("test's data host"),
         :ok <- no_unsupported(db, src, live.database_name),
         :ok <- secure_file(path),
         :ok <- src |> db.dump(live.database_name, path) |> named("dump") do
      try do
        in_scratch(db, dst, scratch, path, rules, fn counts ->
          with :ok <- dst |> db.swap(test.database_name, scratch, old) |> named("swap") do
            migrations = migrate(test, opts)
            _ = db.drop(dst, old)
            {:ok, summary(test, live, rules, counts, migrations)}
          end
        end)
      after
        File.rm(path)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  #
  # The dump path is System.tmp_dir!/0 plus a System.unique_integer/1; no
  # request or proposal field reaches it.
  # Everything between creating the scratch database and the swap. Any
  # failure drops it; so does success (by then it is empty).
  defp in_scratch(db, dst, scratch, path, rules, on_verified) do
    result =
      with :ok <- dst |> db.create_database(scratch) |> named("scratch database"),
           :ok <- dst |> db.load(scratch, path) |> named("load"),
           _ = File.rm(path),
           {:ok, columns} <- dst |> db.columns(scratch) |> named("schema"),
           coverage = Coverage.check(columns, rules.rules),
           {:ok, plan} <- plan(coverage, db.dialect()),
           key = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower),
           :ok <- dst |> db.apply(scratch, key, plan) |> named("anonymise"),
           {:ok, counts} <-
             dst |> db.counts(scratch, Verify.queries(coverage, db.dialect())) |> named("verify"),
           :ok <- verified(counts) do
        on_verified.(length(plan.updates) + length(plan.truncates))
      end

    _ = db.drop(dst, scratch)
    result
  end

  defp running_rules(live) do
    case Anonymise.running_rules(live) do
      {:ok, r} -> {:ok, r}
      {:error, _, message} -> {:error, message}
    end
  end

  defp no_unsupported(db, server, name) do
    case db.unsupported_objects(server, name) do
      {:ok, []} ->
        :ok

      {:ok, objects} ->
        {:error, "live's database has #{Enum.join(objects, ", ")}; refreshing those is not supported yet"}

      {:error, reason} ->
        {:error, "could not inspect live's database: #{inspect(reason)}"}
    end
  end

  @doc "The refresh driver for a project's database engine (B-5302)."
  @spec driver_for(map()) :: module()
  def driver_for(project) do
    case EnvBuilder.db_engine_of(project) do
      :mariadb -> MariaDBRefresh
      :postgresql -> PostgresRefresh
    end
  end

  defp same_engine(test, live) do
    case {EnvBuilder.db_engine_of(test), EnvBuilder.db_engine_of(live)} do
      {same, same} ->
        :ok

      {t, l} ->
        {:error, "test runs #{t} and live runs #{l}; a refresh needs the same database engine"}
    end
  end

  defp plan(coverage, dialect) do
    case Sql.plan(coverage, dialect) do
      {:ok, plan} -> {:ok, plan}
      {:error, errors} -> {:error, "anonymisation refused: " <> Enum.join(errors, "; ")}
    end
  end

  defp verified(counts) do
    case Verify.judge(counts) do
      :ok ->
        :ok

      {:error, failures} ->
        {:error, "verification failed, test keeps its data: " <> Enum.join(failures, "; ")}
    end
  end

  # --- helpers -----------------------------------------------------------------
  # sobelow_skip ["Traversal.FileModule"]
  #
  # The dump path is System.tmp_dir!/0 plus a System.unique_integer/1; no
  # request or proposal field reaches it.
  defp secure_file(path) do
    with :ok <- File.write(path, "", [:exclusive]), do: File.chmod(path, 0o600)
  end

  # Test may be ahead of live: its migrations run on the next VM start.
  defp migrate(test, opts) do
    recycle = Keyword.get(opts, :recycle, &OpsCenter.Domain.FleetControl.recycle/2)

    with %ProjectIntent{} = intent <-
           ProjectIntent
           |> Ash.Query.filter(project_id == ^test.id)
           |> Ash.read_one!(authorize?: false),
         {:ok, _} <- ProjectIntent.request_migrations(intent, authorize?: false),
         [server | _] <- test.target_servers || [],
         {:ok, _} <- recycle.(test.slug, server) do
      "migrations run on #{server}'s new VM"
    else
      [] ->
        "migrations requested; they run on test's next VM start"

      {:error, reason} ->
        "migrations requested; recycle refused (#{inspect(reason)}), they run on test's next VM start"

      _ ->
        "migrations requested; they run on test's next VM start"
    end
  end

  defp summary(test, live, rules, statements, migrations) do
    "refreshed #{test.slug} from #{live.slug} (build #{short(rules.version)}, rules #{rules.digest}, " <>
      "#{statements} statement(s)); #{migrations}"
  end

  defp named(:ok, _what), do: :ok
  defp named({:ok, _} = ok, _what), do: ok
  defp named({:error, reason}, what), do: {:error, "#{what} failed: #{inspect(reason)}"}

  defp supersede_pending(test) do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == @tool and scope_key == ^scope(test) and status == :awaiting_approval)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&AgentActionProposal.reject(&1, "superseded by a newer request", authorize?: false))
  end

  defp scope(test), do: "refresh/#{test.slug}"
  defp short(nil), do: "none"
  defp short(hash), do: String.slice(hash, 0, 12)
  defp email(%{email: e}), do: to_string(e)
  defp email(_), do: "unknown"
end

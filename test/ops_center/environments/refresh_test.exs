defmodule OpsCenter.Environments.RefreshTest do
  @moduledoc """
  B-5264: refresh test from live through anonymisation. The database work
  goes through a driver (`OpsCenter.Environments.RefreshDb`); here a fake
  records every call, so the order, the refusals and the cleanup are pinned
  without a database server. B-5302: the driver follows the engine, and the
  plan is written in the driver's dialect.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Environments
  alias OpsCenter.Environments.Refresh
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.PostgresRefresh

  require Ash.Query

  @hash String.duplicate("a", 64)
  @rules "version: 1\ntables:\n  users:\n    email: fake_email\n  sessions: truncate_table\n"

  @cols [
    %{table: "users", column: "id", data_type: "bigint", nullable: false, max_length: nil},
    %{table: "users", column: "email", data_type: "varchar", nullable: false, max_length: 191},
    %{
      table: "sessions",
      column: "payload",
      data_type: "longtext",
      nullable: true,
      max_length: nil
    }
  ]

  defmodule FakeDb do
    @moduledoc false
    @behaviour OpsCenter.Environments.RefreshDb

    def start(script), do: Agent.start_link(fn -> %{calls: [], script: script} end, name: __MODULE__)

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
    defp record(call), do: Agent.update(__MODULE__, &%{&1 | calls: [call | &1.calls]})
    defp script(key, default), do: Agent.get(__MODULE__, &Map.get(&1.script, key, default))

    @impl true
    def dialect, do: script(:dialect, :mysql)

    @impl true
    def source_server(_live), do: {:ok, "replica-host"}
    @impl true
    def home_server(_project), do: {:ok, "data-host"}

    @impl true
    def unsupported_objects(server, db) do
      record({:unsupported_objects, server, db})
      {:ok, script(:unsupported, [])}
    end

    @impl true
    def dump(server, db, path) do
      record({:dump, server, db})
      File.write!(path, "-- dump")
      :ok
    end

    @impl true
    def create_database(server, name), do: record({:create_database, server, name}) && :ok

    @impl true
    def load(server, db, path) do
      record({:load, server, db, File.exists?(path)})
      :ok
    end

    @impl true
    def columns(server, db) do
      record({:columns, server, db})
      {:ok, script(:columns, [])}
    end

    @impl true
    def apply(server, db, key, plan) do
      record({:apply, server, db, byte_size(key), plan})
      :ok
    end

    @impl true
    def counts(server, db, queries) do
      record({:counts, server, db, length(queries)})
      {:ok, Enum.map(queries, &%{label: &1.label, n: script(:leftover, 0)})}
    end

    @impl true
    def swap(server, target, scratch, old), do: record({:swap, server, target, scratch, old}) && :ok

    @impl true
    def drop(server, name), do: record({:drop, server, name}) && :ok
  end

  setup do
    admin = Factory.create!(:admin)

    t =
      Factory.create!(:project, %{
        slug: "shop_test",
        stack: :laravel,
        database_name: "shop_test",
        target_servers: ["alpha"]
      })

    l =
      Factory.create!(:project, %{
        slug: "shop",
        stack: :laravel,
        database_name: "shop",
        target_servers: ["alpha"]
      })

    {:ok, _} = Environments.link(t.slug, l.slug)

    BuildArtifact.create!(
      %{
        project_id: l.id,
        artifact_hash: @hash,
        artifact_kind: :tarball,
        status: :ready,
        anonymise_rules: @rules
      },
      authorize?: false
    )

    ProjectIntent
    |> Ash.Query.filter(project_id == ^l.id)
    |> Ash.read_one!(authorize?: false)
    |> Ash.Changeset.for_update(:update, %{desired_version: @hash}, authorize?: false)
    |> Ash.update!()

    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: t.id, desired_version: @hash}, authorize?: false)
    |> Ash.create!()

    prev = Application.get_env(:ops_center, :anonymise_schema_reader)
    Application.put_env(:ops_center, :anonymise_schema_reader, fn _ -> {:ok, @cols} end)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :anonymise_schema_reader, prev),
        else: Application.delete_env(:ops_center, :anonymise_schema_reader)
    end)

    %{admin: admin, test_env: t, live: l}
  end

  defp reload(p), do: Ash.get!(OpsCenter.Domain.Project, p.id, authorize?: false)

  defp opts(extra \\ []) do
    test_pid = self()

    Keyword.merge(
      [
        db: FakeDb,
        recycle: fn slug, server ->
          send(test_pid, {:recycled, slug, server})
          {:ok, "ok"}
        end
      ],
      extra
    )
  end

  describe "request/2" do
    test "files an approval-only proposal with live's build and the rules' digest", %{
      admin: admin,
      test_env: t
    } do
      assert {:ok, p} = Refresh.request(t, admin)
      assert p.tool_name == "refresh_test_from_live"
      assert p.status == :awaiting_approval
      assert p.tool_args["test"] == "shop_test"
      assert p.tool_args["live"] == "shop"
      assert p.tool_args["version"] == @hash
      assert is_binary(p.tool_args["digest"])
      assert p.tool_args["requested_by"] == to_string(admin.email)
    end

    test "refuses when coverage is incomplete", %{admin: admin, test_env: t} do
      Application.put_env(:ops_center, :anonymise_schema_reader, fn _ ->
        {:ok,
         @cols ++
           [
             %{
               table: "users",
               column: "name",
               data_type: "varchar",
               nullable: true,
               max_length: 50
             }
           ]}
      end)

      assert {:error, msg} = Refresh.request(t, admin)
      assert msg =~ "users.name"
    end

    test "refuses an unlinked project and a shared database", %{admin: admin, test_env: t} do
      lone = Factory.create!(:project, %{stack: :laravel})
      assert {:error, msg} = Refresh.request(lone, admin)
      assert msg =~ "linked"

      t
      |> Ash.Changeset.for_update(:update, %{database_name: "shop"}, authorize?: false)
      |> Ash.update!()

      assert {:error, msg} = Refresh.request(reload(t), admin)
      assert msg =~ "same database"
    end
  end

  describe "execute/3" do
    test "dump, scratch, anonymise, verify, swap, migrate, clean up: in that order", %{
      test_env: t,
      live: l
    } do
      {:ok, _} = FakeDb.start(%{columns: @cols})

      assert {:ok, outcome} = Refresh.execute(reload(t), reload(l), opts())
      assert outcome =~ "refreshed shop_test from shop"

      calls = FakeDb.calls()
      kinds = Enum.map(calls, &elem(&1, 0))

      assert kinds == [
               :unsupported_objects,
               :dump,
               :create_database,
               :load,
               :columns,
               :apply,
               :counts,
               :swap,
               :drop,
               :drop
             ]

      assert {:dump, "replica-host", "shop"} in calls

      [{:create_database, "data-host", scratch}] =
        Enum.filter(calls, &(elem(&1, 0) == :create_database))

      assert scratch =~ ~r/\Ashop_test__refresh_\d+\z/
      assert {:load, "data-host", ^scratch, true} = Enum.find(calls, &(elem(&1, 0) == :load))

      {:apply, _, ^scratch, 32, plan} = Enum.find(calls, &(elem(&1, 0) == :apply))
      assert plan.truncates == ["TRUNCATE TABLE `sessions`"]

      {:swap, "data-host", "shop_test", ^scratch, old} = Enum.find(calls, &(elem(&1, 0) == :swap))
      assert {:drop, "data-host", old} in calls
      assert {:drop, "data-host", scratch} in calls

      intent =
        ProjectIntent |> Ash.Query.filter(project_id == ^t.id) |> Ash.read_one!(authorize?: false)

      assert %DateTime{} = intent.migrate_requested_at
      assert_received {:recycled, "shop_test", "alpha"}
    end

    test "verification failure: no swap, scratch dropped", %{test_env: t, live: l} do
      {:ok, _} = FakeDb.start(%{columns: @cols, leftover: 2})

      assert {:error, msg} = Refresh.execute(reload(t), reload(l), opts())
      assert msg =~ "users.email"

      kinds = Enum.map(FakeDb.calls(), &elem(&1, 0))
      refute :swap in kinds
      assert List.last(kinds) == :drop
      refute_received {:recycled, _, _}
    end

    test "a column the dumped schema has and the rules don't cover: nothing is applied", %{
      test_env: t,
      live: l
    } do
      cols =
        @cols ++
          [
            %{
              table: "users",
              column: "phone",
              data_type: "varchar",
              nullable: true,
              max_length: 20
            }
          ]

      {:ok, _} = FakeDb.start(%{columns: cols})

      assert {:error, msg} = Refresh.execute(reload(t), reload(l), opts())
      assert msg =~ "users.phone"

      kinds = Enum.map(FakeDb.calls(), &elem(&1, 0))
      refute :apply in kinds
      refute :swap in kinds
      assert List.last(kinds) == :drop
    end

    test "views, routines or triggers in live's database are refused before dumping", %{
      test_env: t,
      live: l
    } do
      {:ok, _} = FakeDb.start(%{columns: @cols, unsupported: ["trigger users_bi"]})

      assert {:error, msg} = Refresh.execute(reload(t), reload(l), opts())
      assert msg =~ "trigger users_bi"
      assert Enum.map(FakeDb.calls(), &elem(&1, 0)) == [:unsupported_objects]
    end
  end

  describe "B-5302: Postgres" do
    test "the driver follows the project's engine" do
      assert Refresh.driver_for(%{stack: :laravel, config: %{}}) ==
               OpsCenter.Infrastructure.MariaDBRefresh

      assert Refresh.driver_for(%{stack: :phoenix, config: %{}}) ==
               PostgresRefresh

      assert Refresh.driver_for(%{stack: :laravel, config: %{"db_engine" => "postgresql"}}) ==
               PostgresRefresh
    end

    test "the plan and the checks are written in the driver's dialect", %{test_env: t, live: l} do
      {:ok, _} = FakeDb.start(%{columns: @cols, dialect: :postgres})

      assert {:ok, _} = Refresh.execute(reload(t), reload(l), opts())

      {:apply, _, _, _, plan} = Enum.find(FakeDb.calls(), &(elem(&1, 0) == :apply))
      assert plan.truncates == [~s(TRUNCATE TABLE "sessions")]
      assert [{update, []}] = plan.updates
      assert update =~ "current_setting('anon.key')"
    end

    test "live and test on different engines are refused before anything runs", %{
      test_env: t,
      live: l
    } do
      {:ok, _} = FakeDb.start(%{columns: @cols})

      l
      |> reload()
      |> Ash.Changeset.for_update(:update, %{config: %{"db_engine" => "postgresql"}}, authorize?: false)
      |> Ash.update!()

      assert {:error, msg} = Refresh.execute(reload(t), reload(l), opts())
      assert msg =~ "engine"
      assert FakeDb.calls() == []
    end
  end

  describe "apply_approved/1" do
    test "a person's approval runs it; an auto-approval doesn't", %{admin: admin, test_env: t} do
      {:ok, _} = FakeDb.start(%{columns: @cols})
      {:ok, p} = Refresh.request(t, admin)

      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'approved', approved_by_email = $1 WHERE id = $2",
        [AutoApprove.approver(), Ecto.UUID.dump!(p.id)]
      )

      :ok = Refresh.apply_approved(opts())
      assert FakeDb.calls() == []

      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'awaiting_approval', approved_by_email = NULL WHERE id = $1",
        [
          Ecto.UUID.dump!(p.id)
        ]
      )

      {:ok, _} =
        Proposals.approve(
          Ash.get!(AgentActionProposal, p.id, authorize?: false),
          "refresh",
          admin
        )

      :ok = Refresh.apply_approved(opts())

      done = Ash.get!(AgentActionProposal, p.id, authorize?: false)
      assert done.status == :executed
      assert done.outcome =~ "refreshed"
    end
  end
end

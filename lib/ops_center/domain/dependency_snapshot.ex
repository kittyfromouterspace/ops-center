defmodule OpsCenter.Domain.DependencySnapshot do
  @moduledoc """
  B-057-dep: per-build dependency manifest captured by the build agent.

  One row per build. The latest row per project is the current dependency
  state. Includes Elixir (hex) and JavaScript (npm) audit results.

  Single writer: build agent via `POST /api/internal/build-queue/:id/dependency-manifest`.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "dependency_snapshots"
    repo OpsCenter.Repo
  end

  code_interface do
    define :create
  end

  actions do
    defaults [:read]

    read :latest_for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [inserted_at: :desc], limit: 1)
    end

    create :create do
      accept [
        :build_queue_id,
        :project_id,
        :elixir_lock,
        :elixir_direct,
        :elixir_outdated,
        :elixir_advisories,
        :js_lock,
        :js_direct,
        :js_outdated,
        :js_advisories,
        :captured_at
      ]

      upsert? true
      upsert_identity :unique_per_build

      upsert_fields [
        :elixir_lock,
        :elixir_direct,
        :elixir_outdated,
        :elixir_advisories,
        :js_lock,
        :js_direct,
        :js_outdated,
        :js_advisories,
        :captured_at
      ]

      # B-1430: a build is the moment the answer changes, so rescan on it rather
      # than making an operator wait up to 24h for the 06:00 sweep to notice.
      # This is also the ONLY path that closes a fixed advisory — the freshness
      # check owns resolution, so without this a shipped fix stays "active" on
      # the board until the next morning.
      #
      # `unique` coalesces a deploy wave: seven projects building together
      # enqueue one sweep, not seven. The insert is deliberately best-effort —
      # a queue problem must never roll back the snapshot write, which is the
      # record of what was actually built.
      change after_action(fn _changeset, snapshot, _context ->
               OpsCenter.Jobs.DepPackageChecker.register_packages_from_snapshot(snapshot)

               try do
                 %{}
                 |> OpsCenter.Jobs.DependencyFreshnessCheck.new(unique: [period: 300])
                 |> Oban.insert()
               rescue
                 e ->
                   require Logger

                   Logger.warning(
                     "DependencySnapshot: could not enqueue freshness rescan: " <>
                       Exception.message(e)
                   )
               end

               {:ok, snapshot}
             end)
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :build_queue_id, :uuid do
      description "References build_queue(id). Unique — one snapshot per build."
      public? true
      allow_nil? false
    end

    attribute :project_id, :uuid do
      description "Denormalised from build_queue.project_id for single-index scan queries."
      public? true
      allow_nil? false
    end

    attribute :elixir_lock, :map do
      description ~s(Parsed mix.lock: %{"dep_name" => "version"})
      public? true
    end

    attribute :elixir_direct, {:array, :string} do
      description "Names of direct Elixir deps from mix.exs"
      public? true
      default []
    end

    attribute :elixir_outdated, :map do
      description "mix hex.outdated output: [{name, current, latest, update_possible}]"
      public? true
    end

    attribute :elixir_advisories, :map do
      description "mix deps.audit output: [{dep, cve, severity, patched_in}]"
      public? true
    end

    attribute :js_lock, :map do
      description ~s(Parsed package-lock.json: %{"pkg" => "version"}. nil if no assets.)
      public? true
    end

    attribute :js_direct, {:array, :string} do
      description "Names of direct JS deps from package.json. nil if no assets."
      public? true
    end

    attribute :js_outdated, :map do
      description "npm outdated output. nil if no assets."
      public? true
    end

    attribute :js_advisories, :map do
      description "npm audit output. nil if no assets."
      public? true
    end

    attribute :captured_at, :utc_datetime_usec do
      description "When the manifest was captured by the build agent."
      public? true
      allow_nil? false
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_per_build, [:build_queue_id]
  end
end

defmodule OpsCenter.Agent.MemoryStaging do
  @moduledoc """
  Fleet-wide, durable staging buffer for project memory (the working-memory tier,
  done properly for a cluster).

  Recollect's `WorkingMemory` is an ephemeral, per-node GenServer — fine for a
  single session, wrong for a fleet where an agent may stage notes on one node
  while the "sleep" job runs on another, and a restart loses the buffer. This
  table is the shared, persistent equivalent: raw (possibly noisy) candidate
  notes land here, then `OpsCenter.Agent.Memory.sleep_project/2` (driven on a
  schedule by `OpsCenter.Jobs.MemorySleep`) distills them via `Recollect.Sleep`
  and promotes the high-signal survivors into permanent, project-scoped memory,
  deleting the staged rows.

  Internal resource — not exposed on MCP; the facade calls it with
  `authorize?: false`. Secret redaction happens at the facade before staging.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "agent_memory_staging"
    repo OpsCenter.Repo
  end

  code_interface do
    define :create
    define :list, action: :read
    define :for_project, args: [:project_slug]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [:project_slug, :content, :importance, :agent, :author, :tags, :metadata]
    end

    read :for_project do
      argument :project_slug, :string, allow_nil?: false
      filter expr(project_slug == ^arg(:project_slug))
      prepare build(sort: [inserted_at: :asc])
    end
  end

  attributes do
    uuid_primary_key :id

    # Project slug, or "shared" for the cross-team pool. Plain string (not an FK)
    # so the shared pseudo-project is representable.
    attribute :project_slug, :string, allow_nil?: false, public?: true

    attribute :content, :string, allow_nil?: false, public?: true

    # 0.0–1.0 signal estimate; feeds the heuristic distiller fallback.
    attribute :importance, :float, default: 0.0, public?: true

    attribute :agent, :string, public?: true
    attribute :author, :string, public?: true
    attribute :tags, {:array, :string}, default: [], public?: true
    attribute :metadata, :map, default: %{}, public?: true

    timestamps()
  end
end

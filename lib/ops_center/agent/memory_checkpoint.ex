defmodule OpsCenter.Agent.MemoryCheckpoint do
  @moduledoc """
  Incremental-harvest checkpoint, **per user per machine** (B-244/B-245 Phase 2).

  Records the last point a given machine+user harvested a coding-agent project,
  so re-runs only ingest sessions modified since (adapted from Worth's
  `Worth.Learning.Checkpoint`). The shared store is fleet-wide, but each
  developer's laptop has its own `~/.claude` / `~/.codex`, so the checkpoint is
  keyed by `node_id` (`user@hostname`) — advancing one machine's cursor never
  hides another machine's unimported sessions.

  Keyed by `(node_id, agent, project_key)` where `project_key` is the coding
  agent's own project identifier (e.g. `-home-dev-code-example_app`).

  Internal resource — not exposed on MCP; the facade calls it with
  `authorize?: false`.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "agent_memory_checkpoint"
    repo OpsCenter.Repo
  end

  code_interface do
    define :for_node, args: [:node_id]
    define :upsert, args: [:node_id, :agent, :project_key, :last_event_at]
  end

  actions do
    defaults [:read]

    read :for_node do
      argument :node_id, :string, allow_nil?: false
      filter expr(node_id == ^arg(:node_id))
    end

    create :upsert do
      upsert? true
      upsert_identity :unique_cursor
      upsert_fields [:last_event_at]
      accept [:node_id, :agent, :project_key, :last_event_at]
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :node_id, :string, allow_nil?: false, public?: true
    attribute :agent, :string, allow_nil?: false, public?: true
    attribute :project_key, :string, allow_nil?: false, public?: true
    attribute :last_event_at, :utc_datetime_usec, allow_nil?: false, public?: true

    timestamps()
  end

  identities do
    identity :unique_cursor, [:node_id, :agent, :project_key]
  end
end

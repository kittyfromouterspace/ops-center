defmodule OpsCenter.ControlPlane.FleetIntent do
  @moduledoc """
  **How many nodes ops_center intends a project to have, and which** (B-1007).

  This exists because a project cannot answer that question about itself. A
  node inside a network partition sees a small, complete, self-consistent
  world; deriving the fleet size from `Node.list()` makes a quorum gate
  vacuous exactly when it matters. ops_center is outside the partition AND is
  the component that decides how many nodes exist, because it does the
  placement. Asking it is not defining the world — it is asking the authority
  whose job is to create it.

  ## Intent, not observation — and why that is the whole point

  `expected_node_count` is derived from `Project.composition` (what ops_center
  INTENDS), never from `ReplicaState` (what is currently up). A denominator
  built from what is running **shrinks during a rollout**, which weakens a
  quorum gate precisely when nodes are churning and the risk of a split-brain
  write is highest. It also counts corpses: a swapped-out VM whose replica row
  has not been reaped is "running" to an observer and gone to reality.

  That failure is not hypothetical. example_app's `CLUSTER_NODES` — built from
  the materialized `Placement` set — declared **8 nodes for a 6-node fleet**,
  carrying two a build host addresses no VM has ever held. The unanimity gate that
  read it stalled every L1 write for an hour on 2026-08-08.

  ## The materialized set is REPORTED, not used

  `Placement` rows are the materialized desired set, and they are what
  `EnvBuilder` turns into `CLUSTER_NODES`. When they disagree with the
  composition, that disagreement is a fact an operator needs — so it is
  surfaced (`materialized.consistent?`, `.extra`, `.missing`) rather than
  quietly averaged in. §1.6: visibility before action.

  A consumer wanting a quorum denominator reads `expected_node_count`. A
  consumer diagnosing why `CLUSTER_NODES` is wrong reads `materialized`.

  ## "I could not look" never renders as an answer

  A project with no composition does not return `expected_node_count: 0` — a
  zero denominator is not a small fleet, it is an unanswered question, and a
  gate dividing by it would pass everything. It falls back to
  `ProjectIntent.replica_servers` and says so in `source`; with neither, the
  call is `{:error, :no_intent}` and the caller must fail closed.
  """

  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent

  @type placement_view :: %{
          name: String.t(),
          server: String.t(),
          role: String.t() | nil,
          caps: [String.t()],
          cpu_units: integer() | nil,
          memory_mb: integer() | nil,
          sidecar_path: String.t() | nil,
          scratch?: boolean(),
          version_pinned: boolean()
        }

  @type t :: %{
          project: String.t(),
          expected_node_count: pos_integer(),
          source: :composition | :replica_servers,
          materialization_enabled?: boolean(),
          placements: [placement_view()],
          materialized: %{
            count: non_neg_integer(),
            consistent?: boolean(),
            extra: [String.t()],
            missing: [String.t()]
          }
        }

  @doc """
  The intended fleet for `slug`.

  `{:error, :not_found}` when no such project, `{:error, :no_intent}` when
  ops_center holds no statement of how big it should be — which is a refusal,
  not a zero.
  """
  @spec for_slug(String.t()) :: {:ok, t()} | {:error, :not_found | :no_intent}
  def for_slug(slug) when is_binary(slug) do
    with {:ok, project} <- fetch(slug),
         %{expected_node_count: n} = view when n > 0 <- build(project) do
      {:ok, view}
    else
      {:error, :not_found} -> {:error, :not_found}
      # A zero count is the unanswered question, and it must never leave this
      # module wearing the shape of an answer — a quorum gate handed 0 passes
      # unconditionally, which is the exact inversion of what it is for.
      %{expected_node_count: 0} -> {:error, :no_intent}
    end
  end

  defp fetch(slug) do
    case Project.by_slug(slug, authorize?: false) do
      {:ok, project} -> {:ok, project}
      _ -> {:error, :not_found}
    end
  end

  defp build(project) do
    desired = Composition.expand(project)
    existing = placements(project)

    {count, source, placements} =
      case desired do
        [] -> fallback(project)
        list -> {length(list), :composition, Enum.map(list, &view_from_attrs(&1, existing))}
      end

    %{
      project: project.slug,
      expected_node_count: count,
      source: source,
      materialization_enabled?: Composition.materialization_enabled?(project),
      placements: Enum.sort_by(placements, &{&1.server, &1.name}),
      materialized: materialized(desired, existing)
    }
  end

  # No composition: the project still runs somewhere, and `replica_servers` is
  # the older statement of that intent. Named in `source` so a consumer can
  # tell which question it got an answer to.
  defp fallback(project) do
    servers =
      case ProjectIntent.for_project(project.id, authorize?: false) do
        {:ok, %{replica_servers: [_ | _] = servers}} -> servers
        _ -> []
      end

    placements =
      Enum.map(servers, fn server ->
        %{
          name: "default",
          server: server,
          role: nil,
          caps: [],
          cpu_units: project.cpu_units,
          memory_mb: project.memory_mb,
          sidecar_path: project.sidecar_path,
          scratch?: is_binary(project.sidecar_path) and project.sidecar_path != "",
          version_pinned: false
        }
      end)

    {length(servers), :replica_servers, placements}
  end

  # The composition is authoritative for identity; the materialized row is
  # consulted only for fields a role-spec may leave nil (they fall back to the
  # Project at read time, and `Placements` already encodes that precedence).
  defp view_from_attrs(attrs, existing) do
    row = Enum.find(existing, &(&1.server_name == attrs.server_name and &1.name == attrs.name))
    pick = fn field -> Map.get(attrs, field) || (row && Map.get(row, field)) end
    sidecar = pick.(:sidecar_path)

    %{
      name: attrs.name,
      server: attrs.server_name,
      role: pick.(:role),
      caps: pick.(:caps) || [],
      cpu_units: pick.(:cpu_units),
      memory_mb: pick.(:memory_mb),
      sidecar_path: sidecar,
      scratch?: is_binary(sidecar) and sidecar != "",
      version_pinned: Map.get(attrs, :version_pinned) || false
    }
  end

  # `extra` is the shape that produced the CLUSTER_NODES defect: a Placement row
  # the composition no longer wants, still contributing a peer to every env
  # build. `missing` is the opposite — intended, never materialized.
  defp materialized(desired, existing) do
    desired_keys = MapSet.new(desired, &key(&1.server_name, &1.name))
    existing_keys = MapSet.new(existing, &key(&1.server_name, &1.name))

    extra = existing_keys |> MapSet.difference(desired_keys) |> Enum.sort()
    missing = desired_keys |> MapSet.difference(existing_keys) |> Enum.sort()

    %{
      count: length(existing),
      consistent?: extra == [] and missing == [],
      extra: extra,
      missing: missing
    }
  end

  defp key(server, name), do: "#{server}/#{name}"

  defp placements(project) do
    case Placement.for_project(project.id, authorize?: false) do
      {:ok, rows} -> rows
      _ -> []
    end
  end
end

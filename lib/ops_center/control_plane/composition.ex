defmodule OpsCenter.ControlPlane.Composition do
  @moduledoc """
  Expands a Project's declarative placement `composition` (a list of role-specs)
  into the DESIRED `Placement` set, and plans the convergence of that desired set
  against the existing `Placement` rows (B-396, manifest §1.7 / §5.1 #32).

  Pure + inert: `expand/1` and `plan/1,2` never write. `apply_plan/2` materialises
  the plan (upsert creates+updates, destroy removes) but is only invoked
  explicitly (the B-397 cutover / an operator / a future authoritative loop) — so
  introducing a composition changes nothing until something applies it, and a
  composition that mirrors the live fleet shape (the B-401 backfill) plans to an
  all-empty diff.

  A role-spec is a map (string or atom keys both accepted):

      %{"name" => "ingest", "role" => "ingest", "servers" => ["server4"],
        "caps" => ["parse"], "cpu_units" => 4, "memory_mb" => 16384,
        "disk_size_mb" => 20480, "sidecar_path" => "/dev/zvol/...",
        "desired_version" => nil, "version_pinned" => true, "config" => %{...}}

  `servers` is the explicit host binding; B-405 (manifest §5.1 #32 (e)) replaces it
  with count+constraint and a scheduler that fills `Placement.server_name`. Every
  field except name/role/servers falls back to the Project / ProjectIntent at read
  time via `OpsCenter.ControlPlane.Placements`, so a minimal role-spec yields a
  minimal placement.
  """
  alias OpsCenter.Domain.Placement

  require Logger

  # The Placement override fields a role-spec can carry (everything but the
  # identity keys project_id / server_name / name). Mirrors Placement's own
  # @override_fields — these are also the diff surface for a placement update.
  @override_fields [
    :role,
    :caps,
    :cpu_units,
    :memory_mb,
    :disk_size_mb,
    :sidecar_path,
    :desired_version,
    :version_pinned,
    :health_check_strategy,
    :config
  ]

  @type placement_attrs :: %{required(atom()) => term()}
  @type plan :: %{
          create: [placement_attrs()],
          update: [placement_attrs()],
          remove: [Placement.t()]
        }

  @doc """
  Expand a project's `composition` into the list of desired `Placement` attrs maps
  — one per (role-spec, server). Returns `[]` for a project with no composition
  (full Project/Intent fallback, no placements). Pure.
  """
  @spec expand(map()) :: [placement_attrs()]
  def expand(%{id: project_id, composition: specs}) when is_list(specs) do
    Enum.flat_map(specs, &expand_spec(project_id, &1))
  end

  def expand(_project), do: []

  @doc """
  The distinct server names a project's composition wants to run on (B-396 step
  d). Pure, derived from `expand/1`. The reconciler folds these into its desired
  server set (UNION with `ProjectIntent.replica_servers`) so editing a
  composition places — and protects from `:unplace` — those servers.

  Pre-re-key this is one VM per `(project, server)`: a server named by more than
  one role-spec (true co-location, e.g. web + ingest on a compute host) collapses to a
  single entry here and runs ONE VM until the `(project, server, name)` re-key
  lands (manifest §5.1 #32d). Returns `[]` for a project with no composition.
  """
  @spec servers(map()) :: [String.t()]
  def servers(project) do
    project |> expand() |> Enum.map(& &1.server_name) |> Enum.uniq()
  end

  @doc """
  Whether per-placement MATERIALIZATION is enabled for this project (B-409) —
  the cutover switch. Read from `Project.config["placement_materialization"]`
  (truthy). Until it is on, the reconciler ignores the composition (yields the
  rolling `replica_servers → "default"` set) and the actuator materializes every
  VM as the single per-slug shape — so a composition can be authored + observed
  on /drift WITHOUT actually co-locating VMs, then activated atomically.
  Per-project so one app cuts over without touching the rest of the fleet.
  """
  @spec materialization_enabled?(map()) :: boolean()
  def materialization_enabled?(%{config: %{} = config}) do
    case config["placement_materialization"] do
      true -> true
      "on" -> true
      "true" -> true
      _ -> false
    end
  end

  def materialization_enabled?(_project), do: false

  defp expand_spec(project_id, spec) do
    name = get(spec, :name)
    servers = get(spec, :servers) || []

    if is_binary(name) and is_list(servers) and servers != [] do
      Enum.map(servers, fn server ->
        base = %{project_id: project_id, server_name: server, name: name}

        Enum.reduce(@override_fields, base, fn field, acc ->
          Map.put(acc, field, override_value(spec, field))
        end)
      end)
    else
      Logger.warning(
        "Composition.expand: skipping malformed role-spec (needs name + non-empty servers): #{inspect(spec)}"
      )

      []
    end
  end

  # version_pinned defaults false / config defaults %{} so a minimal spec equals a
  # minimal Placement row (mirror → no diff); other fields default nil (read-time
  # fallback to Project/ProjectIntent via Placements).
  defp override_value(spec, :version_pinned), do: get(spec, :version_pinned) || false
  defp override_value(spec, :config), do: get(spec, :config) || %{}
  defp override_value(spec, field), do: get(spec, field)

  @doc """
  Compute the convergence plan for `project`: read its existing placements and diff
  the desired set (from `expand/1`) against them. Pure read; no writes. Defensive —
  a read failure resolves to no existing rows (the plan then proposes the full
  desired set, but nothing acts on it until `apply_plan/2`).
  """
  @spec plan(map()) :: plan()
  def plan(project) do
    existing =
      case Placement.for_project(project.id, authorize?: false) do
        {:ok, rows} -> rows
        _ -> []
      end

    plan(expand(project), existing)
  end

  @doc """
  Diff a desired placement-attrs list against existing `Placement` rows, keyed by
  `{server_name, name}`. Returns create / update / remove buckets. `update` carries
  only placements whose override fields actually differ, so a mirroring composition
  yields an all-empty plan. Pure.
  """
  @spec plan([placement_attrs()], [Placement.t()]) :: plan()
  def plan(desired, existing) when is_list(desired) and is_list(existing) do
    existing_by_key = Map.new(existing, &{key(&1), &1})
    desired_by_key = Map.new(desired, &{key(&1), &1})

    create = for {k, attrs} <- desired_by_key, not Map.has_key?(existing_by_key, k), do: attrs

    update =
      for {k, attrs} <- desired_by_key,
          row = existing_by_key[k],
          not is_nil(row),
          differs?(attrs, row),
          do: attrs

    remove = for {k, row} <- existing_by_key, not Map.has_key?(desired_by_key, k), do: row

    %{create: create, update: update, remove: remove}
  end

  @doc """
  Apply a plan (its own, computed from `project`, when `precomputed` is nil):
  upsert created + updated placements, destroy removed ones. Returns counts.

  NOT called by any automatic loop — explicit use only (the B-397 cutover, an
  operator, a future authoritative composition loop). `authorize?: false` like the
  other control-plane writers. Idempotent: a second `apply_plan` over a converged
  composition plans empty and writes nothing.
  """
  @spec apply_plan(map(), plan() | nil) :: %{
          created: non_neg_integer(),
          updated: non_neg_integer(),
          removed: non_neg_integer()
        }
  def apply_plan(project, precomputed \\ nil) do
    p = precomputed || plan(project)

    Enum.each(p.create ++ p.update, &Placement.upsert!(&1, authorize?: false))
    Enum.each(p.remove, &Placement.destroy!(&1, authorize?: false))

    %{created: length(p.create), updated: length(p.update), removed: length(p.remove)}
  end

  # A desired attrs map and a Placement struct both match this — same identity key.
  defp key(%{server_name: s, name: n}), do: {s, n}

  defp differs?(attrs, %Placement{} = row) do
    Enum.any?(@override_fields, fn field ->
      not values_equivalent?(Map.get(attrs, field), Map.get(row, field))
    end)
  end

  # Composition role-specs are JSON (string values); Placement attributes read back
  # typed — notably `health_check_strategy` as an atom (`:http`) against the spec's
  # `"http"`. Treat an atom and its string form as equivalent so a mirroring
  # composition plans to an empty diff (B-466); everything else compares by `==`.
  defp values_equivalent?(a, b) do
    cond do
      a == b -> true
      is_binary(a) and is_atom(b) and not is_nil(b) -> a == Atom.to_string(b)
      is_atom(a) and not is_nil(a) and is_binary(b) -> Atom.to_string(a) == b
      true -> false
    end
  end

  # Tolerate both atom-keyed (programmatic) and string-keyed (DB-stored) role-specs.
  defp get(map, key) when is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end

defmodule OpsCenter.ControlPlane.Placements do
  @moduledoc """
  Resolves the EFFECTIVE per-VM facts for a `(project, server)` replica from its
  `Placement` (B-401), falling back to the owning Project when a field is nil or
  no placement exists.

  The read paths call this so one Project can run differently-sized / -roled VMs
  per host:
    * B-402 — `EnvBuilder` folds `env_overlay/2` (APP_ROLE/CAPS + config)
      over `Project.config`.
    * B-395 — the Fusebox actuator sizes the VM from `resources/2`.

  Defensive by design: any lookup failure (e.g. the `placements` table not yet
  migrated, or the DB briefly unavailable) resolves to nil → full Project
  fallback, so env/spec generation never breaks. When a placement merely mirrors
  its Project (the B-401 backfill), every resolved value equals today's, so the
  rendered env + VM spec are byte-identical.
  """
  alias OpsCenter.ControlPlane.RoleEnv
  alias OpsCenter.Domain.Placement

  require Logger

  @type resources :: %{
          cpu_units: integer() | nil,
          memory_mb: integer() | nil,
          disk_size_mb: integer() | nil,
          sidecar_path: String.t() | nil
        }

  @doc """
  The placement for `(project, server_name)`, or nil — server-level (returns the
  first placement on the host). Used by `resources/2` and `env_overlay/2`, which
  stay per-host until the actuator/EnvBuilder thread a placement name
  (B-395/B-409); pre-co-location there is ≤1 placement per host so this is
  unambiguous.
  """
  @spec for_replica(Ecto.UUID.t(), String.t()) :: Placement.t() | nil
  def for_replica(project_id, server_name) do
    project_id
    |> Placement.for_project!(authorize?: false)
    |> Enum.find(&(&1.server_name == server_name))
  rescue
    e ->
      Logger.debug("Placements.for_replica fallback (#{server_name}): #{Exception.message(e)}")
      nil
  end

  @doc """
  The placement for `(project, server_name, placement_name)`, or nil — the
  name-aware lookup the per-placement pin resolution (B-410) keys on, so two
  co-located same-slug VMs on one host resolve to their OWN pin. nil (→ full
  Project/Intent fallback) on any lookup failure. Byte-identical to `for_replica/2`
  pre-co-location: today's single placement per host carries name "default", which
  is the placement_name the reconciler passes for an un-composed replica.
  """
  @spec for_placement(Ecto.UUID.t(), String.t(), String.t()) :: Placement.t() | nil
  def for_placement(project_id, server_name, placement_name) do
    project_id
    |> Placement.for_project!(authorize?: false)
    |> Enum.find(&(&1.server_name == server_name and &1.name == placement_name))
  rescue
    e ->
      Logger.debug("Placements.for_placement fallback (#{server_name}/#{placement_name}): #{Exception.message(e)}")

      nil
  end

  @doc """
  Effective VM resources for a placement: placement override → Project fallback.
  Keyed on placement_name (B-409) so two co-located placements size independently;
  byte-identical to the old server-keyed lookup for the single "default" placement.
  """
  @spec resources(map(), String.t(), String.t()) :: resources()
  def resources(project, server_name, placement_name \\ "default") do
    placement = for_placement(project.id, server_name, placement_name)

    %{
      cpu_units: pick(placement, :cpu_units, project.cpu_units),
      memory_mb: pick(placement, :memory_mb, project.memory_mb),
      disk_size_mb: pick(placement, :disk_size_mb, project.disk_size_mb),
      sidecar_path: pick(placement, :sidecar_path, project.sidecar_path)
    }
  end

  @doc """
  Effective deploy pin for a replica: the placement's own `desired_version` /
  `version_pinned` override the ProjectIntent's. This is what lets ingest/build
  advance on their own pin while web rolls (B-396). When a placement exists it is
  authoritative for the pin flag; `desired_version` still falls back to the
  intent's rolling version when the placement doesn't pin its own.
  """
  @spec version(map(), String.t(), String.t(), map() | nil) :: %{
          desired_version: String.t() | nil,
          version_pinned: boolean()
        }
  def version(project, server_name, placement_name, intent) do
    placement = for_placement(project.id, server_name, placement_name)
    intent_version = intent && intent.desired_version
    intent_pinned = (intent && intent.version_pinned) || false

    %{
      desired_version: (placement && placement.desired_version) || intent_version,
      version_pinned: if(placement, do: placement.version_pinned, else: intent_pinned)
    }
  end

  @doc """
  The `ProjectIntent` with its `desired_version` / `version_pinned` overlaid from
  the per-placement resolution (B-396), so the reconciler — which reads
  `intent.desired_version` throughout — converges this replica to its OWN pin.
  This is what the Loop / ShadowRun ctx builders thread into `evaluate/1`,
  artifact lookup, and the actuator so ingest/build hold their pin while web
  rolls.

  Byte-identical guarantee: when no placement exists, or it mirrors the intent
  (the B-401 backfill shape), the returned intent is value-identical to the
  input → identical decision + persisted `ReconcilerDecision`. Returns the intent
  unchanged when `project` or `intent` is nil (nothing to resolve against).
  """
  @spec effective_intent(map() | nil, String.t(), String.t(), map() | nil) :: map() | nil
  def effective_intent(nil, _server_name, _placement_name, intent), do: intent
  def effective_intent(_project, _server_name, _placement_name, nil), do: nil

  def effective_intent(project, server_name, placement_name, intent) do
    resolved = version(project, server_name, placement_name, intent)
    %{intent | desired_version: resolved.desired_version, version_pinned: resolved.version_pinned}
  end

  @doc """
  Whether a placement is HTTP-serving — i.e. it should get an HAProxy `be_<slug>`
  backend (B-409). Placement `health_check_strategy` override → Project fallback.
  So a co-located http-less placement (ingest/build/parse, `:heartbeat`) under a
  unified `:http` Project registers NO backend, while the web placement does.
  Byte-identical for a single "default" placement (resolves to the Project's
  strategy).
  """
  @spec http_serving?(map(), String.t(), String.t()) :: boolean()
  def http_serving?(project, server_name, placement_name) do
    placement = for_placement(project.id, server_name, placement_name)
    strategy = (placement && placement.health_check_strategy) || project.health_check_strategy
    strategy in [:http, "http"]
  end

  @doc """
  The project with its `health_check_strategy` overlaid from the placement
  (B-397 fold). Under a composition, a single `:http` Project runs co-located
  http-less placements (ingest/build/parse, `:heartbeat`); every reconciler gate
  that reads `project.health_check_strategy` — the decider's app-heartbeat gate
  (`http_project?`), `SwapBook.http_less?` (the `swap_wait_haproxy` skip), the
  actuator's health-check dispatch, and `unplace_drained?` — must see the
  PLACEMENT's strategy, or a heartbeat placement is wrongly gated on an HAProxy
  backend it never registers and can never converge. Mirrors `effective_intent/4`
  for the pin: overlay the placement's own value, fall back to the Project's.

  Byte-identical to the input project when no placement exists or its
  `health_check_strategy` is nil / equals the Project's (the "default"/web
  placement resolves to `:http`, unchanged).
  """
  @spec effective_project(map() | nil, String.t(), String.t()) :: map() | nil
  def effective_project(nil, _server_name, _placement_name), do: nil

  def effective_project(project, server_name, placement_name) do
    case for_placement(project.id, server_name, placement_name) do
      %{health_check_strategy: strategy}
      when strategy in [:http, :heartbeat, "http", "heartbeat"] ->
        %{project | health_check_strategy: strategy}

      _ ->
        project
    end
  end

  @doc """
  Per-placement env overlay (APP_ROLE / APP_CAPS + `placement.config`),
  to be merged OVER `Project.config` and UNDER the derived core env. Empty when
  there's no placement or no overrides → byte-identical env for unplaced projects.
  """
  @spec env_overlay(map(), String.t(), String.t()) :: %{String.t() => String.t()}
  def env_overlay(project, server_name, placement_name \\ "default") do
    base =
      case for_placement(project.id, server_name, placement_name) do
        nil ->
          %{}

        placement ->
          %{}
          |> RoleEnv.put_role(placement.role)
          |> RoleEnv.put_caps(caps_csv(placement.caps))
          |> Map.merge(stringify(placement.config))
      end

    # B-407/B-409: the placement label the fusebox HeartbeatPump reads back from
    # the env file (`PLACEMENT_NAME=`) → ReplicaState placement key. Emitted only
    # for a NON-default placement so single-placement projects stay byte-identical
    # (no PLACEMENT_NAME line; the pump defaults to "default").
    if placement_name == "default",
      do: base,
      else: Map.put(base, "PLACEMENT_NAME", placement_name)
  end

  defp pick(nil, _key, fallback), do: fallback
  defp pick(placement, key, fallback), do: Map.get(placement, key) || fallback

  defp caps_csv(nil), do: nil
  defp caps_csv([]), do: nil
  defp caps_csv(caps) when is_list(caps), do: Enum.join(caps, ",")

  defp stringify(nil), do: %{}

  defp stringify(config) when is_map(config), do: Map.new(config, fn {k, v} -> {to_string(k), to_string(v)} end)
end

defmodule OpsCenter.ControlPlane.ConfigHash do
  @moduledoc """
  Deterministic sha256 fingerprint of the runtime config a project would
  render today.

  This hash is the input to `ProjectIntent.desired_config_hash` and the
  comparison key against `ReplicaState.observed_config_hash` (which the
  running VM reports back via heartbeat). When the two diverge, the
  reconciler restarts the VM to pick up the new config.

  ## What the hash covers

  Everything that affects the rendered env file:

    * Project attributes that flow into env (port, domain, domains,
      database_name, target_servers, network_id, release_name,
      release_cookie, config map)
    * Per binding: `{env_var_name, secret_service, secret_key, fingerprint}`
      where `fingerprint` is a stable proxy for the secret's *content
      version* (see below). Inactive bindings are excluded.

  ## Why we don't hash plaintext secrets

  Cloak's AES-GCM uses a random IV, so the encrypted ciphertext changes
  every write — hashing it would be unstable. Hashing plaintext would
  require decrypting every secret on every hash call, which is a
  needless attack surface.

  Instead, we use a *fingerprint*: the secret's `id` + `updated_at`.
  This rotates whenever the secret changes (the only times we care
  about), and avoids touching plaintext at all.

  Edge case: editing only a secret's description bumps `updated_at` and
  shifts the hash even though the runtime value is unchanged. The cost
  is one spurious VM restart. Operators can sidestep this by leaving
  descriptions alone in production. We accept this trade-off in
  exchange for never decrypting from this code path.

  ## Determinism

  The hash is computed by:

    1. Building a canonical map.
    2. Encoding via `Jason.encode!/1` after recursively sorting all map
       keys to strings.
    3. sha256 over the resulting bytes; lowercase hex output.

  Same inputs in any order produce the same hash. Two OpsCenter nodes
  computing this for the same project must agree.
  """

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret

  require Ash.Query

  @type fingerprint :: String.t()

  @doc """
  Compute the config hash for a project. Looks up bindings and secret
  fingerprints from the database. Returns `{:ok, sha256_hex}` on
  success or `{:error, reason}` if the underlying DB read fails
  (transient DB errors no longer crash the caller — manifest §1.5,
  Backlog B-006).
  """
  @spec compute(Project.t()) :: {:ok, String.t()} | {:error, term()}
  def compute(%Project{} = project) do
    with {:ok, canonical} <- canonical(project) do
      {:ok, hash_canonical(canonical)}
    end
  end

  @doc """
  The exact canonical map `compute/1` hashes.

  Exposed so a test can assert on what does — and does not — reach the
  hash, rather than re-deriving the answer it means to check.
  """
  @spec canonical(Project.t()) :: {:ok, map()} | {:error, term()}
  def canonical(%Project{} = project) do
    with {:ok, bindings} <- bindings_canonical(project) do
      {:ok,
       %{
         "project" => project_canonical(project),
         "bindings" => bindings,
         # B-016: include the platform (non-secret) env output per server.
         # When EnvBuilder's logic changes (URL constants, cluster
         # derivation, heartbeat config) without any DB row changing,
         # this entry shifts the hash, causing the reconciler to fire
         # `apply_config` for stale replicas on the next boot-time
         # SyncIntent sweep. Secret values are intentionally excluded
         # (they're captured by fingerprints in "bindings" above).
         "platform_env" => platform_env_canonical(project)
       }}
    end
  end

  @doc """
  Hash a pre-built canonical map. Exposed so callers (tests, future
  reconciler) can construct the canonical input themselves and verify
  agreement with `compute/1`.
  """
  @spec hash_canonical(map()) :: String.t()
  def hash_canonical(%{} = canonical) do
    canonical
    |> sort_keys()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Per-server platform env snapshot. Uses EnvBuilder.platform_env_map/2
  # (no secret bindings) so the hash never touches plaintext secrets.
  # Sorted keys → deterministic output across restarts.
  defp platform_env_canonical(project) do
    servers = Enum.sort(project.target_servers || [])

    Map.new(servers, fn server_name ->
      # B-815 / B-317: drop the keys that are emitted but must not FORCE a
      # restart — the self-naming pair (no consumer in an already-running image)
      # and the peer VictoriaLogs endpoints (a read target, inert if stale).
      # Hashing either would fire `apply_config` across the whole fleet, a wave
      # the rolling gate does not serialize across projects.
      # `EnvBuilder.hash_excluded_keys/0` documents the cost of the exclusion.
      env =
        project
        |> EnvBuilder.platform_env_map(server_name)
        # B-3266: a key left out on purpose is hashed as if present, so its
        # removal rides the next deploy instead of forcing a restart.
        |> then(&Map.merge(EnvBuilder.hash_stand_ins(project), &1))
        |> Map.drop(EnvBuilder.hash_excluded_keys())
        |> cluster_identity(project)

      normalized = env |> Enum.sort() |> Map.new()
      {server_name, normalized}
    end)
  rescue
    err ->
      # EnvBuilder failures must not crash ConfigHash — a missing
      # platform env snapshot degrades to the pre-B-016 behavior
      # (hash ignores code-level changes) rather than blocking config
      # hash recomputation entirely.
      require Logger

      Logger.warning("ConfigHash platform_env_canonical failed project=#{project.slug} reason=#{Exception.message(err)}")

      %{}
  end

  # B-2478: the cluster keys name each placement by `<release>_<version>@<ip>`,
  # and for a pool-addressed project the IP comes from `NetworkPool.resolve_ip/4`,
  # which reads LIVE ReplicaState (outgoing siblings, held sibling addresses). So
  # the "desired" hash depended on which replica rows existed when it was
  # computed: a hash written mid-deploy (old-version rows present) differed from
  # the one the next ops_center boot sweep derived, and every example_app deploy
  # was followed hours later by a SECOND fleet-wide apply_config that killed
  # long lakehouse rebuilds (11-03 05:21, 11-04 00:14).
  #
  # The hash keeps the cluster's SHAPE — one release name per placement, sorted,
  # with neither address nor version — so adding/removing a placement still
  # moves it, and an address re-derivation does not. The VM's env is
  # unaffected: actuation still renders the real addresses and node names.
  #
  # The VERSION is stripped too (found in the 2026-11-04 window): node names are
  # `<release>_<12-hex artifact>`, and promoting a new artifact does not
  # recompute `desired_config_hash` (PromoteIntentOnReadyArtifact writes
  # desired_version only). So the stored hash kept the OLD version and the next
  # boot sweep — hours later — "found" a config change and restarted every
  # placement. A version change never needs the config hash: it is delivered by
  # apply_version, which renders the env fresh.
  #
  # ops_center is excluded: its cluster addresses are static per server
  # (`Topology.ops_center_vm_ip/1`, the `wireguard_cluster_nodes/6` ops_center
  # clause), so its hash never wobbled — and changing its format would buy one
  # pointless ops_center self-restart.
  @static_cluster_slugs ["ops_center"]
  @cluster_address_keys ["CLUSTER_IP", "RELEASE_NODE", "CLUSTER_NODES"]

  @doc false
  def cluster_identity(env, %{slug: slug}) when slug in @static_cluster_slugs, do: env

  def cluster_identity(%{"CLUSTER_NODES" => nodes} = env, _project) when is_binary(nodes) do
    topology =
      nodes
      |> String.split(",", trim: true)
      |> Enum.map(&shape_of/1)
      |> Enum.sort()
      |> Enum.join(",")

    env
    |> Map.drop(@cluster_address_keys)
    |> Map.put("CLUSTER_TOPOLOGY", topology)
    |> Map.put("RELEASE_NODE_NAME", env |> Map.get("RELEASE_NODE", "") |> shape_of())
  end

  def cluster_identity(env, _project), do: env

  # `example_app_1f93e50367f4@172.20.4.187` → `example_app`.
  @version_suffix ~r/_[0-9a-f]{12}$/

  defp shape_of(node) do
    node
    |> String.split("@", parts: 2)
    |> hd()
    |> String.replace(@version_suffix, "")
  end

  defp project_canonical(project) do
    %{
      "slug" => project.slug,
      "port" => project.port,
      "domain" => project.domain,
      "domains" => sort_strings(project.domains),
      "database_name" => project.database_name,
      "target_servers" => sort_strings(project.target_servers),
      "network_id" => project.network_id,
      "release_name" => project.release_name,
      "release_cookie" => project.release_cookie,
      "config" => normalize_config(project.config)
    }
  end

  defp bindings_canonical(project) do
    query = Ash.Query.filter(ContainerBinding, project_id == ^project.id and is_active == true)

    case OpsCenter.Ash.SafeRead.read(query, authorize?: false) do
      {:ok, bindings} ->
        sorted =
          bindings
          |> Enum.map(&binding_entry/1)
          |> Enum.sort_by(& &1["env_var_name"])

        {:ok, sorted}

      {:error, _} = err ->
        err
    end
  end

  defp binding_entry(binding) do
    %{
      "env_var_name" => binding.env_var_name,
      "secret_service" => binding.secret_service,
      "secret_key" => binding.secret_key,
      "via" => to_string(binding.via || :env_file),
      "secret_fingerprint" => secret_fingerprint(binding)
    }
  end

  defp secret_fingerprint(binding) do
    case Secret.get_by_service_and_key(
           binding.secret_service,
           binding.secret_key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{is_active: true, id: id, updated_at: %DateTime{} = ts}} ->
        "active:#{id}:#{DateTime.to_iso8601(ts)}"

      {:ok, %{is_active: false}} ->
        "inactive"

      {:ok, nil} ->
        "missing"

      {:error, _} ->
        "missing"
    end
  end

  defp sort_strings(nil), do: []
  defp sort_strings(list) when is_list(list), do: Enum.sort(list)

  defp normalize_config(nil), do: %{}

  defp normalize_config(%{} = m), do: stringify_keys(m)

  defp stringify_keys(%{} = m) do
    Map.new(m, fn {k, v} -> {to_string(k), normalize_value(v)} end)
  end

  defp normalize_value(%{} = m), do: stringify_keys(m)
  defp normalize_value(list) when is_list(list), do: Enum.map(list, &normalize_value/1)

  defp normalize_value(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: to_string(v)

  defp normalize_value(v), do: v

  defp sort_keys(%{} = m) do
    m
    |> Enum.map(fn {k, v} -> {to_string(k), sort_keys(v)} end)
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Jason.OrderedObject.new()
  end

  defp sort_keys(list) when is_list(list), do: Enum.map(list, &sort_keys/1)
  defp sort_keys(v), do: v
end

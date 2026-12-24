defmodule OpsCenterWeb.Api.ArtifactController do
  @moduledoc """
  Internal API for the build pipeline to register content-addressed
  build artifacts.

  Auth: shared `INTERNAL_API_TOKEN` bearer (same pipeline as the rest of
  the internal API).

  Endpoints (all under `/api/internal/artifacts`):

    * `POST /` — create or upsert a `BuildArtifact` row.
    * `POST /:hash/status` — set the artifact's status (e.g. `building` ->
      `ready`, `building` -> `failed`).
    * `POST /:hash/present_on` — mark the artifact's `.ext4` file present
      on a given server after a successful copy.

  See `docs/future-architecture.md`.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server

  require Logger

  # B-1452: registration and status are build-worker-only; `inventory` is the
  # fusebox hosts' report and keeps the host credential.
  plug OpsCenterWeb.Plugs.RequireBuildWorker when action in [:create, :update_status, :present_on]

  defp maybe_record_release_tag(existing, %{release_tag: tag, release_tag_signer: signer})
       when is_binary(tag) and is_binary(signer) do
    existing
    |> Ash.Changeset.for_update(:record_release_tag, %{
      release_tag: tag,
      release_tag_signer: signer
    })
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, updated} -> updated
      _ -> existing
    end
  end

  defp maybe_record_release_tag(existing, _attrs), do: existing

  defp maybe_cron_file(attrs, %{"cron_file" => file}) when is_map(file) or is_nil(file),
    do: Map.put(attrs, :cron_file, file)

  defp maybe_cron_file(attrs, _params), do: attrs

  # B-43: a rebuild of the same commit re-registers the same hash; record the
  # file this build read, and resync when that artifact is what should run.
  defp maybe_record_cron_file(existing, %{cron_file: file}) when existing.cron_file != file do
    existing
    |> Ash.Changeset.for_update(:record_cron_file, %{cron_file: file})
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, updated} ->
        maybe_resync(updated)
        updated

      {:error, err} ->
        Logger.warning("artifact cron_file record failed: #{Exception.message(err)}")
        existing
    end
  end

  defp maybe_record_cron_file(existing, _attrs), do: existing

  defp maybe_resync(%BuildArtifact{project_id: project_id, artifact_hash: hash}) do
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    case OpsCenter.Domain.ProjectIntent.for_project(project_id,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{desired_version: ^hash}} ->
        project_id |> OpsCenter.Jobs.CronFileSync.job() |> Oban.insert()

      _ ->
        :ok
    end
  end

  def create(conn, params) do
    with {:ok, project_slug} <- fetch_string(params, "project_slug"),
         {:ok, artifact_hash} <- fetch_string(params, "artifact_hash"),
         :ok <- check_rules_size(params["anonymise_rules"]),
         {:ok, project} <- get_project(project_slug) do
      attrs = %{
        project_id: project.id,
        artifact_hash: artifact_hash,
        artifact_kind: parse_artifact_kind(params["artifact_kind"]),
        source_ref: params["source_ref"],
        source_branch: params["source_branch"],
        source_ref_from: params["source_ref_from"],
        commit_count: params["commit_count"],
        changed_paths: parse_changed_paths(params["changed_paths"]),
        # B-2021: same nil-vs-empty contract as changed_paths.
        tickets: parse_changed_paths(params["tickets"]),
        # B-4874: set by the builder only for a verified signed tag.
        release_tag: params["release_tag"],
        release_tag_signer: params["release_tag_signer"],
        size_bytes: params["size_bytes"],
        present_on_servers: List.wrap(params["present_on_servers"] || []),
        status: parse_status(params["status"], :pending),
        build_started_at: parse_timestamp(params["build_started_at"]),
        build_finished_at: parse_timestamp(params["build_finished_at"]),
        build_log_excerpt: params["build_log_excerpt"],
        # B-5263: the app's .opscenter/anonymise.yml at this commit.
        anonymise_rules: params["anonymise_rules"]
      }

      # B-43: the builder's normalised `.opscenter/cron.yml` (nil = no file).
      # Only taken when the key is sent, so an older builder changes nothing.
      attrs = maybe_cron_file(attrs, params)

      case BuildArtifact
           # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
           |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
           |> Ash.create() do
        {:ok, artifact} ->
          json(conn, %{
            status: "ok",
            artifact_id: artifact.id,
            artifact_status: artifact.status
          })

        {:error, %Ash.Error.Invalid{errors: errors} = err} ->
          if duplicate_identity?(errors) do
            # Idempotency: artifact already exists. Return the existing row.
            existing =
              project.id
              |> fetch_existing(artifact_hash)
              |> maybe_record_release_tag(attrs)
              |> maybe_record_cron_file(attrs)

            json(conn, %{
              status: "ok",
              artifact_id: existing.id,
              artifact_status: existing.status,
              note: "already_existed"
            })
          else
            Logger.warning("artifact create invalid: #{Exception.message(err)}")
            conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_payload"})
          end
      end
    else
      {:error, :project_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "project_not_found"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})
    end
  end

  def update_status(conn, %{"hash" => hash} = params) do
    with {:ok, project_slug} <- fetch_string(params, "project_slug"),
         {:ok, status_str} <- fetch_string(params, "status"),
         status_atom = parse_status(status_str, nil),
         true <- status_atom != nil || {:error, "invalid_status"},
         {:ok, project} <- get_project(project_slug),
         {:ok, artifact} <- find_artifact(project.id, hash) do
      case artifact
           # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
           |> Ash.Changeset.for_update(:mark_status, %{new_status: status_atom}, authorize?: false)
           |> Ash.update() do
        {:ok, updated} ->
          json(conn, %{status: "ok", artifact_status: updated.status})

        {:error, reason} ->
          Logger.warning("artifact mark_status failed: #{inspect(reason)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "update_failed"})
      end
    else
      {:error, :project_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "project_not_found"})

      {:error, :artifact_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "artifact_not_found"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})

        # (the old `false ->` clause was unreachable: the with-chain above can
        # only fail with {:error, _} tuples — Elixir 1.20's type system flags it)
    end
  end

  def present_on(conn, %{"hash" => hash} = params) do
    with {:ok, project_slug} <- fetch_string(params, "project_slug"),
         {:ok, raw_server} <- fetch_string(params, "server_name"),
         {:ok, server_name} <- canonical_server(raw_server),
         {:ok, project} <- get_project(project_slug),
         {:ok, artifact} <- find_artifact(project.id, hash) do
      case artifact
           # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
           |> Ash.Changeset.for_update(:mark_present_on, %{server_name: server_name}, authorize?: false)
           |> Ash.update() do
        {:ok, updated} ->
          json(conn, %{status: "ok", present_on_servers: updated.present_on_servers})

        {:error, reason} ->
          Logger.warning("artifact mark_present_on failed: #{inspect(reason)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "update_failed"})
      end
    else
      {:error, :project_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "project_not_found"})

      {:error, :artifact_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "artifact_not_found"})

      {:error, {:unknown_server, raw}} ->
        Logger.warning("artifact present_on: unknown server #{inspect(raw)} — not stored (B-106)")
        conn |> put_status(:unprocessable_entity) |> json(%{error: "unknown_server"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})
    end
  end

  # B-106: resolve an inbound server identifier (canonical name OR OS
  # hostname) to the canonical `servers.name`, so `present_on_servers`
  # never accumulates a second vocabulary. Unknown → caller logs + skips.
  defp canonical_server(raw) do
    case Server.resolve_name(raw) do
      {:ok, name} -> {:ok, name}
      :unknown -> {:error, {:unknown_server, raw}}
    end
  end

  defp fetch_string(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "missing_or_blank:#{key}"}
    end
  end

  defp get_project(slug) do
    # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{} = p} -> {:ok, p}
      _ -> {:error, :project_not_found}
    end
  end

  defp find_artifact(project_id, hash) do
    # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
    case BuildArtifact.for_hash(project_id, hash, authorize?: false, not_found_error?: false) do
      {:ok, %BuildArtifact{} = a} -> {:ok, a}
      _ -> {:error, :artifact_not_found}
    end
  end

  defp fetch_existing(project_id, hash) do
    # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
    {:ok, a} = BuildArtifact.for_hash(project_id, hash, authorize?: false)
    a
  end

  # B-120: VM projects register a release tarball (assembled on the host);
  # legacy / bare-metal / unspecified default to :image (the artifact IS the
  # bootable file). Anything unrecognized is treated as :image (safe default).
  defp parse_artifact_kind("tarball"), do: :tarball
  defp parse_artifact_kind(:tarball), do: :tarball
  defp parse_artifact_kind("image"), do: :image
  defp parse_artifact_kind(_), do: :image

  defp parse_status(nil, default), do: default
  defp parse_status("pending", _), do: :pending
  defp parse_status("building", _), do: :building
  defp parse_status("ready", _), do: :ready
  defp parse_status("failed", _), do: :failed
  defp parse_status("gc_eligible", _), do: :gc_eligible
  defp parse_status(_, _), do: nil

  # B-738: nil must survive as nil — it means "range unknown", which is a
  # different fact from an empty list ("range known, nothing changed").
  # Deliberately NOT List.wrap/1, which would collapse the two.
  @max_rules_bytes 262_144

  defp check_rules_size(rules) when is_binary(rules) and byte_size(rules) > @max_rules_bytes,
    do: {:error, "anonymise_rules larger than #{@max_rules_bytes} bytes"}

  defp check_rules_size(_), do: :ok

  defp parse_changed_paths(nil), do: nil

  defp parse_changed_paths(paths) when is_list(paths) do
    Enum.filter(paths, &is_binary/1)
  end

  defp parse_changed_paths(_), do: nil

  defp parse_timestamp(nil), do: nil

  defp parse_timestamp(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_timestamp(_), do: nil

  defp duplicate_identity?(errors) do
    Enum.any?(errors, &duplicate_error?/1)
  end

  defp duplicate_error?(%Ash.Error.Changes.InvalidAttribute{private_vars: vars}) when is_list(vars) do
    constraint = vars |> Keyword.get(:constraint, "") |> to_string()

    Keyword.get(vars, :constraint_type) == :unique or
      String.contains?(constraint, "unique_per_artifact")
  end

  defp duplicate_error?(_), do: false

  @doc """
  Receives authoritative artifact inventory from Fusebox (manifest §5.1 #7).
  Reconciles BuildArtifact.present_on_servers against on-disk truth — both
  directions:

    * **additive** — a `(slug, hash)` present in the report is marked
      present on the reporting host;
    * **subtractive** (B-110) — for every slug the report covers, any
      artifact that lists the host but whose hash is *absent* from the
      report has the host removed. The scanner walks the whole artifact
      dir, so the report is the complete on-disk set for that host; a
      hash missing from it is genuinely gone. Guarded: a host whose
      report is empty strips nothing (a failed/empty scan must not wipe
      the fleet's presence records).

  The host identifier is normalized to the canonical `servers.name`
  (B-106); an unknown host is logged and the whole report skipped rather
  than persisting a hostname-flavored vocabulary.
  """
  def inventory(conn, %{"host" => raw_host, "artifacts" => artifacts}) when is_list(artifacts) do
    case Server.resolve_name(raw_host) do
      :unknown ->
        Logger.warning("Artifact inventory: unknown host #{inspect(raw_host)} — report skipped (B-106)")

        conn |> put_status(:unprocessable_entity) |> json(%{error: "unknown_host"})

      {:ok, host} ->
        added = reconcile_inventory_additive(artifacts, host)
        removed = reconcile_inventory_subtractive(artifacts, host)
        json(conn, %{status: "ok", reconciled: length(added), removed: length(removed)})
    end
  rescue
    e ->
      Logger.warning("Artifact inventory endpoint error: #{inspect(e)}")
      conn |> put_status(:bad_request) |> json(%{error: "Invalid inventory payload"})
  end

  def inventory(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "Missing host or artifacts array"})
  end

  # Mark every present `(slug, hash)` in the report present on `host`.
  defp reconcile_inventory_additive(artifacts, host) do
    Enum.flat_map(artifacts, fn artifact ->
      slug = artifact["slug"]
      hash = artifact["hash"]
      present = artifact["present"] != false

      with true <- present,
           {:ok, slug_str} <- fetch_string(%{"slug" => slug}, "slug"),
           {:ok, project} <- get_project(slug_str),
           {:ok, artifact_row} <- find_artifact(project.id, hash) do
        reconcile_present_on(artifact_row, host, true)
      else
        _ -> []
      end
    end)
  end

  # B-110: for each slug the report covers, strip `host` from any of that
  # slug's artifacts whose hash is NOT in the report's present set. The
  # report is the complete on-disk inventory for the host, so a listed-but-
  # absent hash is a DB lie (GC'd or never-distributed). Scoped to slugs in
  # the report and skipped entirely for an empty report.
  defp reconcile_inventory_subtractive([], _host), do: []

  defp reconcile_inventory_subtractive(artifacts, host) do
    for_result =
      for a <- artifacts, a["present"] != false, is_binary(a["slug"]) and is_binary(a["hash"]) do
        {a["slug"], a["hash"]}
      end

    present_pairs = MapSet.new(for_result)

    artifacts
    |> Enum.map(& &1["slug"])
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn slug ->
      case get_project(slug) do
        {:ok, project} ->
          project.id
          |> artifacts_present_on(host)
          |> Enum.reject(fn row -> MapSet.member?(present_pairs, {slug, row.artifact_hash}) end)
          |> Enum.flat_map(fn row -> strip_present_on(row, host) end)

        _ ->
          []
      end
    end)
  end

  defp artifacts_present_on(project_id, host) do
    require Ash.Query

    BuildArtifact
    |> Ash.Query.filter(project_id == ^project_id and ^host in present_on_servers)
    # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  defp strip_present_on(artifact, host) do
    updated = List.delete(artifact.present_on_servers || [], host)

    # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
    case BuildArtifact.update(artifact, %{present_on_servers: updated}, authorize?: false) do
      {:ok, _} ->
        Logger.warning(
          "Artifact #{String.slice(artifact.artifact_hash || "", 0, 12)}: removed #{host} from present_on_servers — absent from #{host} inventory (B-110)"
        )

        [host]

      {:error, reason} ->
        Logger.warning("B-110 strip_present_on failed hash=#{artifact.artifact_hash} reason=#{inspect(reason)}")

        []
    end
  end

  defp reconcile_present_on(artifact, server_name, true) do
    existing = Map.get(artifact, :present_on_servers, [])

    if server_name in existing do
      []
    else
      # authz: internal API, caller is the build worker (RequireBuildWorker) or a host inventory grant
      BuildArtifact.mark_present_on(artifact, %{server_name: server_name}, authorize?: false)
      [server_name]
    end
  end
end

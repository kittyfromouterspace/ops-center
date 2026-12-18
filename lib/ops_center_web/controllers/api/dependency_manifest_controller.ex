defmodule OpsCenterWeb.Api.DependencyManifestController do
  @moduledoc """
  B-057-dep: receives per-build dependency manifests from the build agent.

  POST /api/internal/build-queue/:id/dependency-manifest
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.DependencySnapshot
  alias OpsCenter.Domain.Project

  require Ash.Query
  require Logger

  plug OpsCenterWeb.Plugs.RequireBuildWorker

  # B-1071: match on `"id"`, which is what the route actually provides.
  #
  # The route is `post "/build-queue/:id/dependency-manifest"`, so the path param
  # is `id`. This clause required `"build_queue_id"`, which nothing ever sent —
  # every request raised `Phoenix.ActionClauseError` (no function clause) and
  # 500'd before reaching any of the logic below.
  #
  # That is the THIRD independent defect on this path, all invisible because
  # capture was gated off: the agent read `build[:project_id]` from a struct
  # (raises, swallowed by a rescue), `BuildTracker` has no `project_id` field to
  # read anyway, and this clause could not match. B-057's dependency manifest was
  # never once delivered end to end.
  def create(conn, %{"id" => _} = params) do
    with {:ok, manifest} <- parse_manifest(params),
         # authz: internal API, caller is the build worker (RequireBuildWorker)
         {:ok, _snapshot} <- DependencySnapshot.create(manifest, authorize?: false) do
      json(conn, %{status: "ok"})
    else
      {:error, :invalid_manifest} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_manifest"})

      {:error, reason} ->
        Logger.warning("DependencyManifestController: upsert failed: #{inspect(reason)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "upsert_failed"})
    end
  end

  defp parse_manifest(params) do
    captured_at = parse_captured_at(params["captured_at"])

    # B-1071: `not is_nil`, NOT `is_binary`.
    #
    # The original guard was `is_binary(captured_at)` — but `parse_captured_at/1`
    # returns `DateTime.to_naive(dt)`, a %NaiveDateTime{}. The guard could
    # therefore never be true, so this function returned `:invalid_manifest` for
    # every well-formed manifest. The FOURTH independent defect on a path that
    # had never carried a request. `parse_captured_at/1` already returns nil for
    # anything unparseable, so nil-checking is the correct test.
    case resolve_project_id(params) do
      {:ok, project_id} when not is_nil(captured_at) ->
        {:ok, build_attrs(params, project_id, captured_at)}

      _ ->
        {:error, :invalid_manifest}
    end
  end

  # B-1071: accept `project_slug` as well as `project_id`.
  #
  # The build agent never had a project_id to send. `BuildTracker` has no such
  # field — `queue_poller` did `build[:project_id]`, which raised (a struct does
  # not implement Access) and was swallowed by a rescue as a warning. Even had it
  # returned nil, this function required `is_binary(project_id)` and would have
  # rejected the manifest as `:invalid_manifest`.
  #
  # So B-057's manifest posting was never functional end to end. Nobody found out
  # because capture is gated on BUILD_AGENT_DEPS_AUDIT, which was never set: the
  # feature was dark, and the dark feature hid a data-flow bug.
  #
  # The agent knows its `project_slug` for certain (it builds out of
  # /build/<slug>), so resolving here is both the smaller change and the more
  # robust contract. `project_id` is still accepted so an older agent keeps working.
  defp resolve_project_id(%{"project_id" => id}) when is_binary(id), do: {:ok, id}

  defp resolve_project_id(%{"project_slug" => slug}) when is_binary(slug) do
    Project
    |> Ash.Query.filter(slug == ^slug)
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{id: id}} -> {:ok, id}
      _ -> :error
    end
  end

  defp resolve_project_id(_), do: :error

  defp build_attrs(params, project_id, captured_at) do
    %{
      build_queue_id: params["id"],
      project_id: project_id,
      elixir_lock: Map.get(params, "elixir_lock", %{}),
      elixir_direct: Map.get(params, "elixir_direct", []),
      elixir_outdated: Map.get(params, "elixir_outdated", %{}),
      elixir_advisories: Map.get(params, "elixir_advisories", %{}),
      js_lock: Map.get(params, "js_lock"),
      js_direct: Map.get(params, "js_direct"),
      js_outdated: Map.get(params, "js_outdated"),
      js_advisories: Map.get(params, "js_advisories"),
      captured_at: captured_at
    }
  end

  defp parse_captured_at(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> DateTime.to_naive(dt)
      _ -> nil
    end
  end

  defp parse_captured_at(_), do: nil
end

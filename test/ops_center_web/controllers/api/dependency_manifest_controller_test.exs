defmodule OpsCenterWeb.Api.DependencyManifestControllerTest do
  @moduledoc """
  B-1071 — the manifest endpoint, which had never successfully received one.

  B-057 built capture, transport, storage, enrichment, alerting and UI for
  dependency advisories. None of it ever ran: capture is gated on
  `BUILD_AGENT_DEPS_AUDIT`, which was never set, and behind that gate sat a
  data-flow bug that would have broken it anyway — the agent sent
  `build[:project_id]` from a `%BuildTracker{}` struct (no Access, and no such
  field), so the POST raised into a rescue, and had it not, this controller
  required `is_binary(project_id)` and would have rejected it.

  Hence `project_slug`: the agent genuinely has it, and the server resolves it.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.DependencySnapshot
  alias OpsCenter.Factory

  require Ash.Query

  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    # These tests exercise queue/artifact semantics with the shared bearer.
    # B-4841 made `:refuse` the default; the auth matrix itself is covered in
    # RequireBuildWorkerTest, so this suite opts into the legacy switch.
    prev_mode = Application.get_env(:ops_center, :build_api_shared_bearer)
    Application.put_env(:ops_center, :build_api_shared_bearer, :allow)

    on_exit(fn ->
      if is_nil(prev_mode),
        do: Application.delete_env(:ops_center, :build_api_shared_bearer),
        else: Application.put_env(:ops_center, :build_api_shared_bearer, prev_mode)
    end)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    project = Factory.create!(:project, %{slug: "dep-#{System.unique_integer([:positive])}"})
    {:ok, project: project}
  end

  defp post_manifest(conn, params) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> post("/api/internal/build-queue/#{Ecto.UUID.generate()}/dependency-manifest", params)
  end

  defp base(extra) do
    Map.merge(
      %{
        "captured_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "elixir_lock" => %{"jason" => "1.4.1"},
        "elixir_direct" => ["jason"]
      },
      extra
    )
  end

  defp snapshots_for(project_id) do
    DependencySnapshot
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.read!(authorize?: false)
  end

  test "accepts project_slug and resolves it to the project", %{conn: conn, project: project} do
    # The shape the build agent actually sends after B-1071.
    resp = post_manifest(conn, base(%{"project_slug" => project.slug}))

    assert json_response(resp, 200)["status"] == "ok"
    assert [snap] = snapshots_for(project.id)
    assert snap.elixir_lock == %{"jason" => "1.4.1"}
    assert snap.elixir_direct == ["jason"]
  end

  test "still accepts an explicit project_id, so an older agent keeps working", %{
    conn: conn,
    project: project
  } do
    resp = post_manifest(conn, base(%{"project_id" => project.id}))

    assert json_response(resp, 200)["status"] == "ok"
    assert [_] = snapshots_for(project.id)
  end

  test "rejects a manifest that identifies no project", %{conn: conn} do
    # The pre-B-1071 failure mode: agent sends neither a usable id nor a slug.
    resp = post_manifest(conn, base(%{}))
    assert json_response(resp, 422)["error"] == "invalid_manifest"
  end

  test "rejects an unknown slug rather than inventing a project", %{conn: conn} do
    resp =
      post_manifest(
        conn,
        base(%{"project_slug" => "no-such-project-#{System.unique_integer([:positive])}"})
      )

    assert json_response(resp, 422)["error"] == "invalid_manifest"
  end

  test "rejects a manifest with no captured_at", %{conn: conn, project: project} do
    params = %{"project_slug" => project.slug, "elixir_lock" => %{}}
    assert json_response(post_manifest(conn, params), 422)["error"] == "invalid_manifest"
  end

  test "a nil project_id does not slip through as a binary", %{conn: conn, project: project} do
    # Exactly what the old agent would have sent had the Access call not raised.
    resp = post_manifest(conn, base(%{"project_id" => nil, "project_slug" => project.slug}))
    # Falls through to slug resolution rather than failing on the nil id.
    assert json_response(resp, 200)["status"] == "ok"
  end
end

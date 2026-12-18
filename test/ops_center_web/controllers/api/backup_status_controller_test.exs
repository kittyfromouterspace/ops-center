defmodule OpsCenterWeb.Api.BackupStatusControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.Database

  require Ash.Query

  @path "/api/internal/backup_status"
  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    :ok
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  defp fetch(name) do
    Database
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one!(authorize?: false)
  end

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  test "rejects without bearer token", %{conn: conn} do
    assert json_response(post(conn, @path, %{"databases" => ["blog"]}), 401)
  end

  test "400 when databases is missing", %{conn: conn} do
    conn = conn |> authed() |> post(@path, %{"timestamp" => "20260730T090406Z"})
    assert json_response(conn, 400)["error"] =~ "databases"
  end

  test "400 when databases is empty — a run that dumped nothing is not a success", %{conn: conn} do
    conn = conn |> authed() |> post(@path, %{"databases" => []})
    assert json_response(conn, 400)["error"] =~ "databases"
  end

  test "records last_backup_at from the script's compact timestamp", %{conn: conn} do
    name = unique("example_app")

    conn =
      conn
      |> authed()
      |> post(@path, %{
        "status" => "completed",
        "timestamp" => "20260730T090406Z",
        "databases" => [name]
      })

    assert json_response(conn, 200)["status"] == "ok"
    assert fetch(name).last_backup_at == ~U[2026-07-30 09:04:06Z]
  end

  test "accepts ISO8601 too", %{conn: conn} do
    name = unique("blog")

    conn =
      conn
      |> authed()
      |> post(@path, %{"timestamp" => "2026-07-30T09:04:06Z", "databases" => [name]})

    assert json_response(conn, 200)["status"] == "ok"
    assert fetch(name).last_backup_at == ~U[2026-07-30 09:04:06Z]
  end

  test "advances ONLY the databases that succeeded — the partial-run case", %{conn: conn} do
    ok_db = unique("blog")
    failed_db = unique("example_app")

    # The failed one exists but was never dumped in this run, so it must not be
    # touched. This is the 2026-07-30 shape: the run reported overall success
    # while omitting example_app and ops_center entirely.
    Database.create!(%{name: failed_db, owner: "x"}, authorize?: false)

    conn =
      conn
      |> authed()
      |> post(@path, %{"timestamp" => "20260730T090406Z", "databases" => [ok_db]})

    assert json_response(conn, 200)["recorded"] == [ok_db]
    assert fetch(ok_db).last_backup_at == ~U[2026-07-30 09:04:06Z]
    assert fetch(failed_db).last_backup_at == nil
  end

  test "re-reporting is idempotent and moves the timestamp forward", %{conn: conn} do
    name = unique("ops_center")

    post(authed(conn), @path, %{"timestamp" => "20260729T020000Z", "databases" => [name]})
    assert fetch(name).last_backup_at == ~U[2026-07-29 02:00:00Z]

    post(authed(conn), @path, %{"timestamp" => "20260730T090406Z", "databases" => [name]})
    assert fetch(name).last_backup_at == ~U[2026-07-30 09:04:06Z]
  end

  test "does not clobber fields the pg monitor owns", %{conn: conn} do
    name = unique("other_app")
    Database.create!(%{name: name, owner: "lf", size_mb: 811}, authorize?: false)

    post(authed(conn), @path, %{"timestamp" => "20260730T090406Z", "databases" => [name]})

    row = fetch(name)
    assert row.last_backup_at == ~U[2026-07-30 09:04:06Z]
    # `record_backup` upserts only last_backup_at — size/owner stay the
    # DatabaseMonitor's (manifest §4 invariant 1, one writer per field).
    assert row.size_mb == 811
    assert row.owner == "lf"
  end

  test "400 on an unparseable timestamp rather than silently stamping now", %{conn: conn} do
    conn = conn |> authed() |> post(@path, %{"timestamp" => "yesterday", "databases" => ["blog"]})
    assert json_response(conn, 400)["error"] =~ "timestamp"
  end
end

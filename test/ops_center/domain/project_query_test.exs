defmodule OpsCenter.Domain.ProjectQueryTest do
  @moduledoc """
  B-528/B-531: the read-only tenant-DB query MCP surface. Access is decided by
  `ProjectQuery.Checks.DbQueryAccess`: a caller with a `User.db_query_group` tag is
  confined to that mission group (overriding admin); an untagged caller gets the
  default rule (admin ⇒ any enabled project, else member of the queried project).
  These cover authorization, the SQL guard (early rejection), and the allow-list —
  all of which resolve BEFORE any DB connection is opened. The happy path (an
  enabled project returning rows) needs a live tenant DB + the `<slug>_ro` role and
  is not exercised here — same boundary FleetControl draws around real fusebox RPC.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Domain.ProjectQuery
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    # An untagged admin + an existing (ungrouped, not-enabled) project — the
    # authorized subject for the guard/allow-list tests (an untagged admin clears
    # authorization for any existing project via the default rule).
    admin = Factory.create!(:admin)
    project = Factory.create!(:project)
    {:ok, admin: admin, project: project}
  end

  defp tag!(user, group), do: User.set_db_query_group!(user, group, authorize?: false)

  defp join(user, project) do
    ProjectMembership.add_member!(
      %{project_id: project.id, user_id: user.id, role: :member},
      authorize?: false
    )
  end

  defp run(params, actor) do
    ProjectQuery
    |> Ash.ActionInput.for_action(:run_project_query, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp error(params, actor) do
    assert {:ok, %{"error" => msg}} = run(params, actor)
    msg
  end

  # --- authorization: untagged default rule ------------------------------------

  test "untagged admin clears authorization for any existing project", %{
    admin: admin,
    project: project
  } do
    # Reaching "not enabled" proves auth passed (a denied caller gets %Forbidden{}).
    assert error(%{project: project.slug, sql: "SELECT 1"}, admin) =~ "not enabled"
  end

  test "untagged non-admin non-member is forbidden", %{project: project} do
    outsider = Factory.create!(:user)

    assert {:error, %Forbidden{}} =
             run(%{project: project.slug, sql: "SELECT 1"}, outsider)
  end

  test "untagged non-admin member of the project clears authorization", %{project: project} do
    member = Factory.create!(:user)
    join(member, project)
    assert error(%{project: project.slug, sql: "SELECT 1"}, member) =~ "not enabled"
  end

  test "an unknown project is forbidden (no row to authorize against)", %{admin: admin} do
    assert {:error, %Forbidden{}} =
             run(%{project: "no_such_project_xyz", sql: "SELECT 1"}, admin)
  end

  test "the tool stays exposed on /mcp: empty-input pre-check authorizes (AshAi can? filtering)" do
    # AshAi lists MCP tools by calling Ash.can? with an EMPTY input. If the policy
    # denies the empty case, run_project_query is filtered out of the exposed list
    # for EVERY caller ("Tool not found"). It must authorize for any authenticated
    # actor; per-project confinement is enforced at call time (project present).
    plain = Factory.create!(:user)

    assert Ash.can?({ProjectQuery, :run_project_query}, plain,
             run_queries?: false,
             maybe_is: true
           )
  end

  # --- authorization: db_query_group tag (B-531) -------------------------------

  test "a tagged caller can query a project in their group", %{} do
    user = :user |> Factory.create!() |> tag!("example_app")
    mm = Factory.create!(:project, %{mission_group: "example_app"})
    assert error(%{project: mm.slug, sql: "SELECT 1"}, user) =~ "not enabled"
  end

  test "a tagged ADMIN cannot query a project outside their group — tag overrides admin (B-531)",
       %{} do
    # The core isolation: an admin tagged to example_app cannot reach other_app.
    admin = :admin |> Factory.create!() |> tag!("example_app")
    lf = Factory.create!(:project, %{mission_group: "other_app"})

    assert {:error, %Forbidden{}} =
             run(%{project: lf.slug, sql: "SELECT 1"}, admin)
  end

  test "a tagged admin keeps access inside their group but loses it outside", %{} do
    admin = :admin |> Factory.create!() |> tag!("example_app")
    mm = Factory.create!(:project, %{mission_group: "example_app"})
    other = Factory.create!(:project, %{mission_group: "other_app"})

    assert error(%{project: mm.slug, sql: "SELECT 1"}, admin) =~ "not enabled"
    assert {:error, %Forbidden{}} = run(%{project: other.slug, sql: "SELECT 1"}, admin)
  end

  test "a tagged caller cannot query an ungrouped project", %{project: ungrouped} do
    user = :user |> Factory.create!() |> tag!("example_app")

    assert {:error, %Forbidden{}} =
             run(%{project: ungrouped.slug, sql: "SELECT 1"}, user)
  end

  # --- SQL guard + allow-list (run for an authorized caller) -------------------

  test "rejects non-read-only statements before touching the DB", %{
    admin: admin,
    project: project
  } do
    assert error(%{project: project.slug, sql: "UPDATE foo SET x = 1"}, admin) =~ "read-only"
    assert error(%{project: project.slug, sql: "DELETE FROM foo"}, admin) =~ "read-only"
    assert error(%{project: project.slug, sql: "DROP TABLE foo"}, admin) =~ "read-only"
  end

  test "rejects multiple statements", %{admin: admin, project: project} do
    assert error(%{project: project.slug, sql: "SELECT 1; SELECT 2"}, admin) =~ "single statement"
  end

  test "rejects a blank/degenerate query", %{admin: admin, project: project} do
    # A whitespace-only sql is rejected upstream by Ash (:string trims + treats
    # blank as a missing required argument) before our guard runs.
    assert {:error, %Ash.Error.Invalid{}} = run(%{project: project.slug, sql: "   "}, admin)

    # A lone ";" survives Ash (non-blank) and is caught by our guard as empty.
    assert error(%{project: project.slug, sql: ";"}, admin) =~ "Empty"
  end

  test "hard-refuses the ops_center control-plane DB even for an authorized caller", %{
    admin: admin
  } do
    # The broker refuses ops_center on its slug regardless of the flag. A row must
    # exist for the untagged admin to clear authorization and reach the broker.
    Factory.create!(:project, %{slug: "ops_center", mission_group: "ops_center"})
    assert error(%{project: "ops_center", sql: "SELECT 1"}, admin) =~ "control-plane"
  end

  test "refuses a known project that is not agent_query_enabled", %{
    admin: admin,
    project: project
  } do
    # Factory projects default to agent_query_enabled = false.
    assert error(%{project: project.slug, sql: "SELECT 1"}, admin) =~ "not enabled"
  end

  test "a trailing semicolon on a single statement is tolerated (guard passes, allow-list decides)",
       %{admin: admin, project: project} do
    # A valid single SELECT with a trailing ';' must not be mis-flagged as
    # multi-statement; it should proceed to the allow-list check and fail there.
    assert error(%{project: project.slug, sql: "SELECT 1;"}, admin) =~ "not enabled"
  end

  test "every call writes an audit row, success or error", %{admin: admin, project: project} do
    error(%{project: project.slug, sql: "SELECT 1"}, admin)

    audit =
      OpsCenter.Domain.QueryAudit
      |> Ash.Query.filter(project_slug == ^project.slug)
      |> Ash.read_one!(authorize?: false)

    assert audit.outcome == :error
    assert audit.outcome_reason =~ "not enabled"
    assert audit.actor_id == admin.id
    assert audit.sql_text == "SELECT 1"
    assert is_integer(audit.duration_ms)
  end

  # B-615: cell/1 must normalize EVERY Postgrex-decoded term to a JSON-safe value
  # and never raise — a struct passes is_map/1 but is not Enumerable, so the old
  # is_map branch 500'd the whole query on inet/range/interval/etc.
  describe "cell/1 JSON normalization (B-615)" do
    test "scalars, timestamps, jsonb maps and arrays pass through" do
      assert ProjectQuery.cell(42) == 42
      assert ProjectQuery.cell(true) == true
      assert ProjectQuery.cell(nil) == nil
      assert ProjectQuery.cell(Decimal.new("3.14")) == "3.14"
      assert ProjectQuery.cell(~D[2026-07-14]) == "2026-07-14"
      # jsonb decodes to a plain (non-struct) map — still normalized recursively.
      assert ProjectQuery.cell(%{"k" => Decimal.new("1")}) == %{"k" => "1"}
      assert ProjectQuery.cell([1, Decimal.new("2")]) == [1, "2"]
    end

    test "inet / cidr stringify (IPv4 + netmask + IPv6)" do
      assert ProjectQuery.cell(%Postgrex.INET{address: {10, 0, 0, 1}, netmask: nil}) == "10.0.0.1"

      assert ProjectQuery.cell(%Postgrex.INET{address: {10, 0, 0, 0}, netmask: 24}) ==
               "10.0.0.0/24"

      assert ProjectQuery.cell(%Postgrex.INET{address: {0, 0, 0, 0, 0, 0, 0, 1}, netmask: nil}) ==
               "::1"
    end

    test "range stringifies with inclusivity brackets" do
      range = %Postgrex.Range{lower: 1, upper: 5, lower_inclusive: true, upper_inclusive: false}
      assert ProjectQuery.cell(range) == "[1,5)"

      unbounded = %Postgrex.Range{
        lower: :unbound,
        upper: 5,
        lower_inclusive: false,
        upper_inclusive: true
      }

      assert ProjectQuery.cell(unbounded) == "(,5]"
    end

    test "any other struct falls back to a string instead of raising" do
      # The regression guard: a struct we don't special-case (here a stdlib URI,
      # standing in for Postgrex.Interval / Lexeme / MACADDR) must NOT 500.
      assert is_binary(ProjectQuery.cell(URI.parse("https://example.com")))
    end
  end

  # B-1471 (SEC-12): the advertised 1 MB response cap is real. The old cap
  # admitted the FIRST row at any size (`and acc != []`), measured in Erlang
  # term bytes — a permitted query could return one enormous value. The cap
  # now skips oversized rows and is measured on the response encoding.
  describe "B-1471: response byte cap (cap_rows/1)" do
    test "a single oversized first row is dropped, later small rows kept" do
      huge = [String.duplicate("x", 1_100_000)]
      small = ["small-row"]

      {kept, truncated?} = ProjectQuery.cap_rows([huge, small, small])

      assert kept == [small, small]
      assert truncated?
    end

    test "many small rows within the cap pass through untouched" do
      rows = Enum.map(1..500, &["row-#{&1}"])

      {kept, truncated?} = ProjectQuery.cap_rows(rows)

      assert kept == rows
      refute truncated?
    end

    test "rows past the cap are dropped, order preserved, truncated set" do
      row = ["abcdefgh"]
      rows = List.duplicate(row, 200_000)

      {kept, truncated?} = ProjectQuery.cap_rows(rows)

      assert truncated?
      assert length(kept) in 1..(length(rows) - 1)
      assert kept == Enum.take(rows, length(kept))
    end
  end
end

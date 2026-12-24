defmodule OpsCenterWeb.Components.AnonymisePanelTest do
  @moduledoc "B-5263: the read-only anonymisation panel (DATABASE and PIPELINE tabs)."
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Rules
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenterWeb.Components.AnonymisePanel

  @cols [
    %{table: "users", column: "id", data_type: "bigint"},
    %{table: "users", column: "email", data_type: "varchar"},
    %{table: "users", column: "bio", data_type: "text"},
    %{table: "users", column: "allergies", data_type: "varchar"}
  ]

  defp result(yaml) do
    {:ok, rules} = Rules.parse(yaml)

    {:ok,
     %{
       coverage: Coverage.check(@cols, rules),
       rules: rules,
       version: String.duplicate("a", 64),
       digest: "d1g3st"
     }}
  end

  defp render_panel(result), do: render_component(&AnonymisePanel.panel/1, result: result)

  test "uncovered columns are listed and the verdict says so" do
    html = render_panel(result("version: 1\ntables:\n  users:\n    email: fake_email\n"))
    assert html =~ "data-anonymise-verdict=\"uncovered\""
    assert html =~ "users.bio"
    assert html =~ "users.allergies"
    assert html =~ "defaults to null"
    refute html =~ "users.email</span> needs a rule"
  end

  test "full coverage says so, with the rules' digest and build" do
    html =
      render_panel(result("version: 1\ntables:\n  users:\n    email: fake_email\n    bio: \"null\"\n"))

    assert html =~ "data-anonymise-verdict=\"covered\""
    assert html =~ "d1g3st"
    assert html =~ "aaaaaaaaaaaa"
  end

  test "a refused keep is shown" do
    html =
      render_panel(result("version: 1\ntables:\n  users:\n    email: keep\n    bio: keep\n    allergies: keep\n"))

    assert html =~ "data-anonymise-verdict=\"refused\""
    assert html =~ "users.allergies"
  end

  test "a missing piece is explained" do
    html = render_panel({:error, :no_rules, "build abc has no .opscenter/anonymise.yml"})
    assert html =~ "data-anonymise-verdict=\"no_rules\""
    assert html =~ ".opscenter/anonymise.yml"
  end

  test "nil renders nothing (not loaded)" do
    assert render_panel(nil) =~ ~r/\A\s*\z/
  end

  describe "on the mission page" do
    setup %{conn: conn} do
      prev = Application.get_env(:ops_center, :anonymise_schema_reader)
      Application.put_env(:ops_center, :anonymise_schema_reader, fn _ -> {:ok, @cols} end)
      prev_inline = Application.get_env(:ops_center, :tab_load_inline)
      Application.put_env(:ops_center, :tab_load_inline, true)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:ops_center, :anonymise_schema_reader, prev),
          else: Application.delete_env(:ops_center, :anonymise_schema_reader)

        if is_nil(prev_inline),
          do: Application.delete_env(:ops_center, :tab_load_inline),
          else: Application.put_env(:ops_center, :tab_load_inline, prev_inline)
      end)

      %{conn: log_in_user(conn, Factory.create!(:admin))}
    end

    defp running!(attrs) do
      p = Factory.create!(:project, Map.merge(%{stack: :laravel, database_name: "shop"}, attrs))
      hash = String.duplicate("a", 64)

      BuildArtifact.create!(
        %{
          project_id: p.id,
          artifact_hash: hash,
          artifact_kind: :tarball,
          status: :ready,
          anonymise_rules: "version: 1\ntables:\n  users:\n    email: fake_email\n"
        },
        authorize?: false
      )

      ProjectIntent
      |> Ash.Changeset.for_create(:create, %{project_id: p.id, desired_version: hash}, authorize?: false)
      |> Ash.create!()

      p
    end

    test "the DATABASE tab shows coverage", %{conn: conn} do
      p = running!(%{})
      {:ok, view, _} = live(conn, ~p"/missions/#{p.slug}?tab=database")
      assert render(view) =~ "data-anonymise-verdict=\"uncovered\""
    end

    test "the PIPELINE tab shows it for a test project only", %{conn: conn} do
      t = running!(%{environment: :test})
      {:ok, view, _} = live(conn, ~p"/missions/#{t.slug}?tab=pipeline")
      assert has_element?(view, "[data-anonymise]")

      plain = running!(%{})
      {:ok, view, _} = live(conn, ~p"/missions/#{plain.slug}?tab=pipeline")
      refute has_element?(view, "[data-anonymise]")
    end
  end
end

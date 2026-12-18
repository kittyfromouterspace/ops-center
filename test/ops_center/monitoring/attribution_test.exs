defmodule OpsCenter.Monitoring.AttributionTest do
  @moduledoc """
  Pure attribution rules: who owns a finding, and who should see it.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Attribution
  alias OpsCenter.Monitoring.Finding

  @lf "id-lf"
  @mm "id-mm"
  @blog "id-blog"

  defp ctx do
    %{
      slug_to_id: %{"other_app" => @lf, "example_app" => @mm, "blog" => @blog},
      ids: MapSet.new([@lf, @mm, @blog]),
      db_to_slugs: %{"lf_db" => ["other_app"], "shared_db" => ["example_app", "blog"]},
      server_to_ids: %{"server4" => [@lf, @mm], "server5" => [@blog]},
      loaded: true
    }
  end

  defp finding(attrs) do
    struct!(%Finding{rule_module: Foo, severity: :warning, message: "m"}, attrs)
  end

  defp resolve(attrs, service_name \\ "x"), do: Attribution.resolve(finding(attrs), service_name, ctx())

  test "the explicit project field wins" do
    r = resolve(project: "other_app", metadata: %{"project_slug" => "blog"})
    assert r.project_id == @lf
    assert r.affected == %{@lf => :owner}
  end

  test "legacy metadata keys are read in order" do
    assert resolve(metadata: %{"project_slug" => "blog"}).project_id == @blog
    assert resolve(metadata: %{"project" => "example_app"}).project_id == @mm
    assert resolve(metadata: %{"slug" => "other_app"}).project_id == @lf
    assert resolve(metadata: %{"project_id" => @mm}).project_id == @mm
  end

  test "a key holding something that is not a real slug invents no owner" do
    r = resolve([metadata: %{"project" => "default", "project_id" => "nope"}], "artifact_gc")
    assert r.project_id == nil
    assert r.affected == %{}
  end

  test "a database owned by one project makes it the owner" do
    assert resolve(metadata: %{"database" => "lf_db"}).project_id == @lf
  end

  test "a shared database has no single owner but affects every project on it" do
    r = resolve(metadata: %{"database_name" => "shared_db"})
    assert r.project_id == nil
    assert r.affected == %{@mm => :shared, @blog => :shared}
  end

  test "the scope itself, or its first segment, names the project" do
    assert resolve([], "blog").project_id == @blog
    assert resolve([], "other_app/quill@2.0.3").project_id == @lf
  end

  test "an unowned host finding affects every project on that host" do
    r = resolve([metadata: %{"server" => "server4"}], "server4")
    assert r.project_id == nil
    assert r.host == "server4"
    assert r.affected == %{@lf => :host, @mm => :host}
  end

  test "the host is also found in the scope" do
    assert resolve([], "haproxy.service/server5").affected == %{@blog => :host}
  end

  test "an OWNED finding on a host does not fan out to the neighbours" do
    r = resolve(project: "blog", metadata: %{"server" => "server4"})
    assert r.affected == %{@blog => :owner}
  end

  test "explicit affected projects are added as :shared; the owner keeps :owner" do
    r = resolve(project: "blog", affected_projects: ["example_app", "blog", "ghost"])
    assert r.affected == %{@blog => :owner, @mm => :shared}
  end

  test "a COUNT in projects_affected is ignored, not looked up" do
    assert resolve(metadata: %{"projects_affected" => 3}).affected == %{}
  end

  describe "names_to_ids/1" do
    test "a project is found by slug, release name and OTP app name" do
      names =
        Attribution.names_to_ids([
          %{id: "b", slug: "blog", release_name: "blog", release_module: "BlogApp.Release"},
          %{
            id: "o",
            slug: "ops_center",
            release_name: "ops_center",
            release_module: "OpsCenter.Release"
          }
        ])

      assert names["blog"] == "b"
      assert names["blog_app"] == "b"
      assert names["ops_center"] == "o"
    end

    test "an alias never shadows another project's slug, and a shared alias is dropped" do
      names =
        Attribution.names_to_ids([
          %{id: "a", slug: "alpha", release_name: "beta"},
          %{id: "b", slug: "beta", release_name: nil},
          %{id: "c", slug: "gamma", release_name: "shared"},
          %{id: "d", slug: "delta", release_name: "shared"}
        ])

      assert names["beta"] == "b"
      refute Map.has_key?(names, "shared")
    end
  end
end

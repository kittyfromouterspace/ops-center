defmodule OpsCenter.Domain.FleetStatusEnvironmentTest do
  @moduledoc """
  B-64: get_logs / get_vm_logs take an optional `environment` (test | live |
  none), resolved from the projects in the database, so syslog-only senders
  and apps on an older runtime (no `environment` field) are covered too.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Environments
  alias OpsCenter.Factory

  defp project!(attrs \\ %{}), do: Factory.create!(:project, attrs)

  defp linked_pair do
    t = project!()
    l = project!()
    {:ok, _} = Environments.link(t.slug, l.slug)
    {t, l}
  end

  describe "resolve_log_environment/2 with a project" do
    test "no environment leaves the project as it is" do
      assert {:ok, [project: "anything"]} = FleetStatus.resolve_log_environment("anything", nil)
      assert {:ok, [project: "anything"]} = FleetStatus.resolve_log_environment("anything", " ")
    end

    test "picks that member of the project's pair, from either slug" do
      {t, l} = linked_pair()

      for slug <- [t.slug, l.slug] do
        assert {:ok, [project: tslug]} = FleetStatus.resolve_log_environment(slug, "test")
        assert tslug == t.slug
        assert {:ok, [project: lslug]} = FleetStatus.resolve_log_environment(slug, "LIVE")
        assert lslug == l.slug
      end
    end

    test "a missing side answers with a message" do
      t = project!(%{environment: :test})
      assert {:error, msg} = FleetStatus.resolve_log_environment(t.slug, "live")
      assert msg =~ "#{t.slug} has no live environment"
    end

    test "none matches only a project without an environment" do
      p = project!()
      assert {:ok, [project: slug]} = FleetStatus.resolve_log_environment(p.slug, "none")
      assert slug == p.slug

      {t, _l} = linked_pair()
      assert {:error, msg} = FleetStatus.resolve_log_environment(t.slug, "none")
      assert msg =~ "is a test project"
    end

    test "an unknown project with an environment answers with a message" do
      assert {:error, msg} = FleetStatus.resolve_log_environment("no-such-project", "test")
      assert msg =~ "no project"
    end
  end

  describe "resolve_log_environment/2 without a project" do
    test "lists every project in that environment" do
      {t, l} = linked_pair()
      lone_live = project!(%{environment: :live})
      unset = project!()

      assert {:ok, [projects: tests]} = FleetStatus.resolve_log_environment(nil, "test")
      assert t.slug in tests
      refute l.slug in tests

      assert {:ok, [projects: lives]} = FleetStatus.resolve_log_environment(nil, "live")
      assert l.slug in lives and lone_live.slug in lives
      refute t.slug in lives

      assert {:ok, [projects: nones]} = FleetStatus.resolve_log_environment(nil, "none")
      assert unset.slug in nones
      refute t.slug in nones or l.slug in nones
    end

    test "an environment with no projects answers with a message" do
      assert {:error, msg} = FleetStatus.resolve_log_environment(nil, "test")
      assert msg =~ "no project is in environment test"
    end

    test "no environment changes nothing" do
      assert {:ok, []} = FleetStatus.resolve_log_environment(nil, nil)
    end
  end

  test "an unknown environment lists the valid values" do
    assert {:error, msg} = FleetStatus.resolve_log_environment("x", "staging")
    assert msg =~ "test, live or none"
  end

  test "get_logs answers a resolution error as text, without querying" do
    assert FleetStatus.logs(environment: "staging", limit: 10) =~ "test, live or none"

    assert FleetStatus.logs(project: "no-such-project", environment: "test", limit: 10) =~
             "no project"
  end
end

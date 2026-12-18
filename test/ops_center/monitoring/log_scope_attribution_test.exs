defmodule OpsCenter.Monitoring.LogScopeAttributionTest do
  @moduledoc """
  B-3229 — a log scope is a process name. It must become a project/host-scoped
  key before persistence, or routing, ownership and the board's blast radius
  all disagree about what the finding is about.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenter.Monitoring.Attribution

  test "an app alias resolves to its project and prefixes the scope" do
    Factory.create!(:project, %{slug: "blog", release_module: "BlogApp.Release"})

    result = Attribution.resolve_log_scope("blog_app", [])

    assert result.project_id
    assert result.scope_key == "blog/blog_app"
  end

  test "a host ident with no single project becomes a host scope" do
    result = Attribution.resolve_log_scope("kernel", [%{"host" => "server5"}])

    assert result.project_id == nil
    assert result.host == "server5"
    assert result.scope_key == "host:server5/kernel"
  end

  test "a VM IP in a BEAM node name resolves to the host, then its project" do
    server = Factory.create!(:server, %{name: "server5", hostname: "server5"})
    project = Factory.create!(:project, %{slug: "blog"})
    # One project on the host → an unambiguous owner for a host-level ident.
    {:ok, _} =
      Ash.create(
        ReplicaState,
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "blog-1",
          vm_name: "blog-1",
          observed_ip: "172.20.5.116",
          beam_node_name: "blog_43ed79600ed0@172.20.5.116"
        },
        action: :record_heartbeat,
        authorize?: false
      )

    result =
      Attribution.resolve_log_scope("kernel", [
        %{"node" => "blog_43ed79600ed0@172.20.5.116"}
      ])

    assert result.host == "server5"
    assert result.project_id == project.id
    assert result.scope_key == "blog/kernel"
  end
end

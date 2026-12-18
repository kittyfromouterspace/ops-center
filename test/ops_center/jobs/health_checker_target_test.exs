defmodule OpsCenter.Jobs.HealthCheckerTargetTest do
  @moduledoc """
  B-1050: the HTTP health check must be aimed at something that can answer.

  `check_project/4` used to take the freshest-heartbeat replica of the PROJECT
  with no regard for its role. Under a composition the target was therefore
  whichever VM happened to heartbeat last: example_app runs web x2 (serving) plus
  ingest/compute/build/parse (not), and its only health check had landed on
  `example-app-build` at 172.20.7.44:4000, sitting `econnrefused` continuously.

  A check that cannot pass by construction is worse than none — permanently red,
  unactionable, and it teaches everyone to skip the row. On the day this was
  found a genuinely dead compute node went unnoticed for 90 minutes on the same
  project.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Placement
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.HealthChecker

  defp slug, do: "p-#{System.unique_integer([:positive])}"
  defp place!(attrs), do: Placement.upsert!(attrs, authorize?: false)

  defp replica(server_id, placement_name), do: %{server_id: server_id, placement_name: placement_name}

  describe "http_serving?/3 — which replicas are probeable at all" do
    test "a co-located http-less placement is NOT probed, its web sibling IS" do
      # The exact live shape: one :http project whose composition mixes serving
      # and non-serving roles.
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})
      names = %{"srv-1" => "server4"}

      place!(%{project_id: project.id, server_name: "server4", name: "web", role: "web"})

      place!(%{
        project_id: project.id,
        server_name: "server4",
        name: "build",
        role: "build",
        health_check_strategy: :heartbeat
      })

      assert HealthChecker.http_serving?(project, replica("srv-1", "web"), names)

      refute HealthChecker.http_serving?(project, replica("srv-1", "build"), names),
             "the build node has no HTTP server — probing it can only ever report econnrefused"
    end

    test "an ordinary single-placement :http project is unchanged" do
      # The regression that would matter most: this job probes every project, and
      # the overwhelming majority have one plain placement.
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})

      assert HealthChecker.http_serving?(project, replica("srv-1", "default"), %{
               "srv-1" => "server4"
             })
    end

    test "a replica with no placement_name is treated as \"default\"" do
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})

      assert HealthChecker.http_serving?(project, %{server_id: "srv-1"}, %{"srv-1" => "server4"})
    end

    test "an UNRESOLVABLE server falls back to probing, not to silence" do
      # Degrading to "check nothing" would turn a lookup failure into an invisible
      # project, which is the failure this ticket exists to remove. Degrade toward
      # doing the check instead.
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})

      assert HealthChecker.http_serving?(project, replica("unknown-server", "web"), %{}),
             "an :http project with an unknown server is still probed"
    end

    test "an unresolvable server on a :heartbeat project is still not probed" do
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :heartbeat})

      refute HealthChecker.http_serving?(project, replica("unknown-server", "default"), %{})
    end

    test "a placement may also opt IN under a :heartbeat project" do
      # The mirror case, and the reason this resolves per placement rather than
      # simply excluding known-bad roles.
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :heartbeat})

      place!(%{
        project_id: project.id,
        server_name: "server4",
        name: "api",
        role: "web",
        health_check_strategy: :http
      })

      assert HealthChecker.http_serving?(project, replica("srv-1", "api"), %{"srv-1" => "server4"})
    end
  end
end

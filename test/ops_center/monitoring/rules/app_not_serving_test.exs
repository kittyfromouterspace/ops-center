defmodule OpsCenter.Monitoring.Rules.AppNotServingTest do
  @moduledoc """
  B-87: an HTTP app that stops answering while its VM runs and its in-VM
  heartbeat is fresh (a runtime that sends it from its own loop) or was never
  sent must produce an alert, and a healthy app must not.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Monitoring.Rules.AppNotServing, as: Rule

  @now ~U[2026-12-31 12:00:00Z]

  defp ago(seconds), do: DateTime.shift(@now, second: -seconds)

  defp replica(opts \\ []) do
    %{
      project_id: opts[:project_id] || "p1",
      server_id: opts[:server_id] || "s1",
      placement_name: "default",
      health: Keyword.get(opts, :health, :ok),
      last_heartbeat_at: ago(Keyword.get(opts, :pump_age, 20)),
      app_last_heartbeat_at: Keyword.get(opts, :app_heartbeat_at, ago(30)),
      app_probe_status: Keyword.get(opts, :probe, "unreachable"),
      app_probe_at: ago(Keyword.get(opts, :probe_age, 30)),
      metadata: %{"server_name" => opts[:server] || "server1"}
    }
  end

  describe "not_serving?/2" do
    test "fresh in-VM heartbeat but the host probe reads unreachable: not serving" do
      # The PHP and Node runtimes send the heartbeat from their own loop; it
      # keeps going when the web server is gone.
      assert Rule.not_serving?(replica(), @now)
    end

    test "fresh heartbeat with http_error or no_ip: not serving" do
      assert Rule.not_serving?(replica(probe: "http_error"), @now)
      assert Rule.not_serving?(replica(probe: "no_ip"), @now)
    end

    test "an app that never sent a heartbeat and reads unreachable: not serving" do
      assert Rule.not_serving?(replica(app_heartbeat_at: nil), @now)
    end

    test "a healthy app (probe ok) is serving" do
      refute Rule.not_serving?(replica(probe: "ok"), @now)
      refute Rule.not_serving?(replica(probe: "ok", app_heartbeat_at: nil), @now)
    end

    test "no current evidence is not judged: old reading, no reading, VM down, silent pump" do
      refute Rule.not_serving?(replica(probe_age: 600), @now)
      refute Rule.not_serving?(replica(probe: nil), @now)
      refute Rule.not_serving?(replica(health: :down), @now)
      refute Rule.not_serving?(replica(pump_age: 600), @now)
    end

    test "cases AppHeartbeatStale already owns are left to it" do
      # A heartbeat that went stale.
      refute Rule.not_serving?(replica(app_heartbeat_at: ago(900)), @now)
      # Never reported, probe no_ip / http_error (B-38).
      refute Rule.not_serving?(replica(app_heartbeat_at: nil, probe: "no_ip"), @now)
      refute Rule.not_serving?(replica(app_heartbeat_at: nil, probe: "http_error"), @now)
    end
  end

  describe "probe_applies?/2" do
    test "http_error says nothing when the project's health path is not the one the host asks" do
      refute Rule.probe_applies?(replica(probe: "http_error"), %{health_path: "/up"})
      assert Rule.probe_applies?(replica(probe: "http_error"), %{health_path: "/health"})
      assert Rule.probe_applies?(replica(probe: "http_error"), %{health_path: nil})
      assert Rule.probe_applies?(replica(probe: "unreachable"), %{health_path: "/up"})
    end
  end

  describe "findings/5" do
    @project %{id: "p1", slug: "example_app"}
    @projects %{"p1" => @project}

    test "one of two replicas: a warning that names the share and the reading" do
      bad = [replica(server: "server1")]

      assert [f] = Rule.findings(bad, %{"p1" => 2}, @projects, MapSet.new(), MapSet.new())
      assert f.scope_key == "example_app"
      assert f.severity == :warning
      assert f.message =~ "1/2"
      assert f.message =~ "unreachable"
      assert f.metadata["servers"] == ["server1"]
      refute f.metadata["all_replicas"]
    end

    test "every replica: still one warning (the grace holds it), marked ALL" do
      bad = [replica(server: "server1"), replica(server_id: "s2", server: "server2")]

      assert [f] = Rule.findings(bad, %{"p1" => 2}, @projects, MapSet.new(), MapSet.new())
      assert f.severity == :warning
      assert f.message =~ "ALL 2"
      assert f.metadata["all_replicas"]
    end

    test "quiet for a paused project, a deploying project and an unknown project" do
      bad = [replica()]

      assert [] = Rule.findings(bad, %{"p1" => 1}, @projects, MapSet.new(["p1"]), MapSet.new())
      assert [] = Rule.findings(bad, %{"p1" => 1}, @projects, MapSet.new(), MapSet.new(["p1"]))
      assert [] = Rule.findings(bad, %{"p1" => 1}, %{}, MapSet.new(), MapSet.new())
    end
  end

  describe "evaluate/0" do
    defp project!(attrs) do
      project =
        Factory.create!(
          :project,
          Map.merge(
            %{slug: "ans#{System.unique_integer([:positive])}", health_check_strategy: :http},
            attrs
          )
        )

      ProjectIntent
      |> Ash.Changeset.for_create(:create, %{project_id: project.id}, authorize?: false)
      |> Ash.create!()

      project
    end

    defp server!, do: Factory.create!(:server, %{name: "ans-srv-#{System.unique_integer([:positive])}"})

    defp heartbeat!(project, attrs) do
      now = DateTime.utc_now()

      Factory.heartbeat!(
        project,
        server!(),
        Map.merge(
          %{
            observed_ip: "172.20.1.50",
            app_last_heartbeat_at: now,
            app_probe_at: DateTime.shift(now, second: -20)
          },
          attrs
        )
      )
    end

    test "an HTTP app that stops answering produces a finding; a healthy app and a worker do not" do
      silent = project!(%{})
      heartbeat!(silent, %{app_probe_status: "unreachable"})

      healthy = project!(%{})
      heartbeat!(healthy, %{app_probe_status: "ok"})

      # A worker has no listener: its probe always reads unreachable.
      worker = project!(%{health_check_strategy: :heartbeat})
      heartbeat!(worker, %{app_probe_status: "unreachable"})

      slugs = Enum.map(Rule.evaluate(), & &1.scope_key)

      assert silent.slug in slugs
      refute healthy.slug in slugs
      refute worker.slug in slugs
    end

    test "a static site that never sent a heartbeat and stops answering produces a finding" do
      site = project!(%{})
      heartbeat!(site, %{app_last_heartbeat_at: nil, app_probe_status: "unreachable"})

      assert [f] = Enum.filter(Rule.evaluate(), &(&1.scope_key == site.slug))
      assert f.message =~ "ALL 1"
    end
  end

  describe "rule metadata" do
    test "notifies after a grace, with a runbook that exists" do
      assert Rule.route() == :notify
      assert Rule.notify_grace_seconds() == 180
      assert Rule.runbook_path() == "app-not-serving.md"
      assert File.exists?(Path.join("infrastructure/runbooks", Rule.runbook_path()))
      assert Rule in OpsCenter.Monitoring.Registry.rules()
      assert OpsCenter.Monitoring.Category.for_alert_type(:app_not_serving) == :availability
    end
  end
end

defmodule OpsCenter.Jobs.HealthCheckerHostProbeTest do
  @moduledoc """
  B-86: the direct request from the control-plane VM to a replica is not always
  an open path (the same-host guest firewall opens only a fixed list of app
  ports). The host agent's own probe of the app is. When the direct request
  fails at connection level and the host has just heard the app answer, the
  health row must not read critical.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.HealthChecker

  # Nothing listens on port 1 of loopback: the direct request is refused at once.
  @closed_port 1

  defp project! do
    Factory.create!(:project, %{
      slug: "hc#{System.unique_integer([:positive])}",
      port: @closed_port,
      health_check_strategy: :http
    })
  end

  defp replica!(project, attrs) do
    server = Factory.create!(:server, %{name: "hc-srv-#{System.unique_integer([:positive])}"})
    Factory.heartbeat!(project, server, Map.merge(%{observed_ip: "127.0.0.1"}, attrs))
  end

  defp row!(project) do
    assert :ok = HealthChecker.perform(%Oban.Job{})
    assert {:ok, [check]} = HealthCheck.for_project(project.id, authorize?: false)
    check
  end

  defp ago(seconds), do: DateTime.shift(DateTime.utc_now(), second: -seconds)

  test "direct request fails, the host probe just read ok: the row passes and says which path answered" do
    project = project!()
    replica!(project, %{app_probe_status: "ok", app_probe_at: ago(30)})

    check = row!(project)

    assert check.status == :passing
    assert check.output =~ "host probe"
    assert check.output =~ "direct request failed"
    assert check.metadata["source"] == "host_probe"
    assert is_nil(check.response_time_ms)
  end

  test "direct request fails and the host probe reads unreachable: critical" do
    project = project!()
    replica!(project, %{app_probe_status: "unreachable", app_probe_at: ago(30)})

    check = row!(project)

    assert check.status == :critical
    assert check.output =~ "Connection failed"
    assert check.output =~ "host probe: unreachable"
  end

  test "an old ok from the host probe is not evidence about now: critical" do
    project = project!()
    replica!(project, %{app_probe_status: "ok", app_probe_at: ago(600)})

    assert row!(project).status == :critical
  end

  test "no host probe reading at all: critical, as before" do
    project = project!()
    replica!(project, %{})

    check = row!(project)

    assert check.status == :critical
    assert check.output =~ "Connection failed"
    refute check.output =~ "host probe"
  end
end

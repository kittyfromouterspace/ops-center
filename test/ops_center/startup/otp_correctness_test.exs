defmodule OpsCenter.Startup.OtpCorrectnessTest do
  @moduledoc """
  B-1466 regression tests for the three OTP-correctness defects:
  OTP-01 (startup ordering), OTP-02 (SafeRead dynamic-repo restore),
  OTP-03 is covered in Converger.RunnerTest.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory
  alias OpsCenter.Startup.ObanStarter

  describe "OTP-01: startup ordering" do
    test "the Oban child defers the standby decision to start time" do
      child = OpsCenter.Application.oban_child()

      # The trap: the children list is built before Supervisor.start_link, so
      # the spec must NOT call StandbyCheck.standby?/0 eagerly. It defers to
      # ObanStarter, which starts after OpsCenter.Repo.
      assert child.start == {ObanStarter, :start_link, [[]]}
      assert child.type == :supervisor
    end

    test "ObanStarter builds the Oban child with the fleet peer policy" do
      # StandbyCheck runs against a live Repo here (DataCase checked out the
      # sandbox for this process), so init returns real child specs.
      assert {:ok, {%{intensity: _, period: _}, children}} =
               ObanStarter.init(:ok)

      oban_child = Enum.find(children, fn spec -> match?(%{id: Oban}, spec) end)
      assert oban_child, "ObanStarter must start Oban"

      {_m, _f, [opts]} = oban_child.start
      assert Keyword.get(opts, :peer) == Oban.Peers.Global
    end

    test "the monitor bootstrap is a supervised child, present by default and gated off" do
      prev = Application.get_env(:ops_center, :start_monitor_bootstrap)

      on_exit(fn ->
        if is_nil(prev) do
          Application.delete_env(:ops_center, :start_monitor_bootstrap)
        else
          Application.put_env(:ops_center, :start_monitor_bootstrap, prev)
        end
      end)

      Application.delete_env(:ops_center, :start_monitor_bootstrap)

      assert OpsCenter.Application.monitor_bootstrap_child() == [
               OpsCenter.Startup.MonitorBootstrap
             ]

      Application.put_env(:ops_center, :start_monitor_bootstrap, false)
      assert OpsCenter.Application.monitor_bootstrap_child() == []
    end
  end

  describe "OTP-02: SafeRead preserves the caller's dynamic repo" do
    setup do
      prev_pool = Application.get_env(:ops_center, :control_plane_pool)
      Application.put_env(:ops_center, :control_plane_pool, true)

      on_exit(fn ->
        Application.put_env(:ops_center, :control_plane_pool, prev_pool)
        OpsCenter.Repo.put_dynamic_repo(OpsCenter.Repo)
      end)

      :ok
    end

    test "a caller's non-default dynamic repo survives a raised SafeRead" do
      # Start from the default, then route the process somewhere else.
      _previous = OpsCenter.Repo.put_dynamic_repo(self())

      result =
        SafeRead.read(Project,
          authorize?: false,
          repo: OpsCenter.ControlPlaneRepo
        )

      assert match?({:error, _}, result)

      assert OpsCenter.Repo.get_dynamic_repo() == self(),
             "the caller's dynamic repo must be restored, not reset to OpsCenter.Repo"
    end

    test "restoration holds across all four wrappers" do
      _previous = OpsCenter.Repo.put_dynamic_repo(self())

      _ =
        SafeRead.read_one(Project,
          authorize?: false,
          repo: OpsCenter.ControlPlaneRepo
        )

      assert OpsCenter.Repo.get_dynamic_repo() == self()

      _ =
        SafeRead.get(Project, Ecto.UUID.generate(),
          authorize?: false,
          repo: OpsCenter.ControlPlaneRepo
        )

      assert OpsCenter.Repo.get_dynamic_repo() == self()

      _ =
        SafeRead.read_first(Project,
          authorize?: false,
          repo: OpsCenter.ControlPlaneRepo
        )

      assert OpsCenter.Repo.get_dynamic_repo() == self()
    end

    test "a successful read through the default repo leaves no routing behind" do
      project = Factory.create!(:project)

      assert {:ok, [_]} = SafeRead.read(Project, authorize?: false)

      assert OpsCenter.Repo.get_dynamic_repo() == OpsCenter.Repo
      assert project.id
    end
  end
end

defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxConsoleLogsTest do
  @moduledoc """
  B-5179: how much of a VM's serial console goes to the log store: all of it
  for stacks without their own log shipping, the system part (not the app's
  logger lines) for BEAM stacks, unless the project's config says otherwise.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator

  defp project(stack, config \\ %{}), do: %{stack: stack, config: config}

  test "BEAM stacks ship their own logs: only the system part of the console" do
    assert Actuator.console_logs(project(:phoenix)) == :system
    assert Actuator.console_logs(project(:otp)) == :system
    assert Actuator.console_logs(project(nil)) == :system
  end

  test "every other stack sends its whole console" do
    for stack <- [:laravel, :php_plain, :nextjs, :flask, :static, :custom] do
      assert Actuator.console_logs(project(stack)) == :all, "#{stack}"
    end
  end

  test "the project's config overrides the stack default" do
    assert Actuator.console_logs(project(:phoenix, %{"console_logs" => "all"})) == :all
    assert Actuator.console_logs(project(:phoenix, %{"console_logs" => true})) == :all
    assert Actuator.console_logs(project(:phoenix, %{"console_logs" => "off"})) == :off
    assert Actuator.console_logs(project(:laravel, %{"console_logs" => false})) == :off
    assert Actuator.console_logs(project(:laravel, %{"console_logs" => "system"})) == :system
    assert Actuator.console_logs(project(:laravel, %{"console_logs" => "junk"})) == :all
    assert Actuator.console_logs(project(:laravel, nil)) == :all
  end
end

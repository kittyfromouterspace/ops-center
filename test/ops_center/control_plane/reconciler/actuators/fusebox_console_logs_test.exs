defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxConsoleLogsTest do
  @moduledoc """
  B-5179: a VM's serial console goes to the log store only for stacks that do
  not ship their own logs, unless the project's config says otherwise.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator

  defp project(stack, config \\ %{}), do: %{stack: stack, config: config}

  test "BEAM stacks ship their own logs: console stays on the host" do
    refute Actuator.console_logs?(project(:phoenix))
    refute Actuator.console_logs?(project(:otp))
    refute Actuator.console_logs?(project(nil))
  end

  test "every other stack sends its console" do
    for stack <- [:laravel, :php_plain, :nextjs, :flask, :static, :custom] do
      assert Actuator.console_logs?(project(stack)), "#{stack}"
    end
  end

  test "the project's config overrides the stack default" do
    assert Actuator.console_logs?(project(:phoenix, %{"console_logs" => true}))
    assert Actuator.console_logs?(project(:phoenix, %{"console_logs" => "on"}))
    refute Actuator.console_logs?(project(:laravel, %{"console_logs" => false}))
    refute Actuator.console_logs?(project(:laravel, %{"console_logs" => "off"}))
    assert Actuator.console_logs?(project(:laravel, %{"console_logs" => "junk"}))
    assert Actuator.console_logs?(project(:laravel, nil))
  end
end

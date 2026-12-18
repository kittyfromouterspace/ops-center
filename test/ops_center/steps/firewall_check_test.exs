defmodule OpsCenter.Steps.FirewallCheckTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Steps.FirewallCheck

  test "skips (not passes) where ansible-playbook is missing" do
    assert %{status: :skip, output: out} = FirewallCheck.run(ansible?: false, cwd: ".")
    assert out =~ "skipped"
  end
end

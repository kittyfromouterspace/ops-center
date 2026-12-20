defmodule OpsCenter.AddonsNoDbTest do
  # A caller whose database owner is gone (a shared sandbox owner that died,
  # or a process outside the sandbox) still gets the environment entry:
  # CodingAgent must not crash because the registry is unreachable.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias OpsCenter.Addons

  setup do
    saved =
      Enum.map(
        [:coding_agent_url, :coding_agent_token],
        &{&1, Application.fetch_env(:ops_center, &1)}
      )

    Application.put_env(:ops_center, :coding_agent_url, "http://agents.test")
    Application.put_env(:ops_center, :coding_agent_token, "service-token")

    on_exit(fn ->
      Sandbox.mode(OpsCenter.Repo, :manual)

      for {k, v} <- saved do
        case v do
          {:ok, val} -> Application.put_env(:ops_center, k, val)
          :error -> Application.delete_env(:ops_center, k)
        end
      end
    end)
  end

  test "a dead shared sandbox owner falls back to the environment entry" do
    parent = self()

    owner =
      spawn(fn ->
        :ok = Sandbox.checkout(OpsCenter.Repo)
        Sandbox.mode(OpsCenter.Repo, {:shared, self()})
        send(parent, :shared)
        receive do: (:stop -> :ok)
      end)

    assert_receive :shared
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert %{slug: "agents", base_url: "http://agents.test", source: :env} =
             Addons.entry("agents")
  end
end

defmodule OpsCenter.Agent.Memory.CheckpointTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Memory.Checkpoint

  test "node_id is user@hostname" do
    assert Checkpoint.node_id() =~ "@"
  end

  describe "record/3 + since_map/1 (per node)" do
    test "records cursors per (agent, project_key) and reads them back as a since map" do
      node = "tester@machine-#{System.unique_integer([:positive])}"
      ts = ~U[2026-06-20 12:00:00.000000Z]

      :ok =
        Checkpoint.record(
          node,
          %{claude_code: ["-home-dev-code-example_app"], codex: ["example_app"]},
          ts
        )

      assert %{
               "claude_code" => %{"-home-dev-code-example_app" => iso},
               "codex" => %{"example_app" => _}
             } = Checkpoint.since_map(node)

      assert iso =~ "2026-06-20"
    end

    test "upsert advances an existing cursor" do
      node = "tester@machine-#{System.unique_integer([:positive])}"

      :ok = Checkpoint.record(node, %{codex: ["example_app"]}, ~U[2026-06-01 00:00:00.000000Z])
      :ok = Checkpoint.record(node, %{codex: ["example_app"]}, ~U[2026-06-21 00:00:00.000000Z])

      assert %{"codex" => %{"example_app" => iso}} = Checkpoint.since_map(node)
      assert iso =~ "2026-06-21"
    end

    test "cursors are isolated per node (per user per machine)" do
      node_a = "alice@laptop-#{System.unique_integer([:positive])}"
      node_b = "bob@laptop-#{System.unique_integer([:positive])}"

      :ok = Checkpoint.record(node_a, %{codex: ["example_app"]}, ~U[2026-06-20 00:00:00.000000Z])

      assert %{"codex" => %{"example_app" => _}} = Checkpoint.since_map(node_a)
      assert Checkpoint.since_map(node_b) == %{}
    end
  end
end

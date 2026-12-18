defmodule OpsCenter.Monitoring.Rules.BootTokenStuckTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.BootTokenStuck

  @now ~U[2026-06-04 12:00:00Z]

  # findings/5 is pure — feed it plain token shapes, a project_id =>
  # desired_version map, and two MapSets of {project_id, server_name}:
  # already-bootstrapped (healthy + converged) and in-swap (B-132) replicas.
  defp token(overrides) do
    Map.merge(
      %{
        project_id: "p1",
        slug: "blog",
        server_name: "server1",
        vm_name: "blog-abc123",
        artifact_hash: "abc123",
        status: :active,
        consumed_at: nil,
        inserted_at: DateTime.shift(@now, minute: -15)
      },
      Map.new(overrides)
    )
  end

  @desired %{"p1" => "abc123"}
  @none MapSet.new()
  # B-132: empty in-swap set — no VM is mid-swap.
  @no_swaps MapSet.new()

  describe "findings/5" do
    test "fires for an active, unconsumed, current-version token older than 10 min (VM not bootstrapped)" do
      assert [%Finding{} = f] =
               BootTokenStuck.findings([token([])], @desired, @none, @no_swaps, @now)

      assert f.scope_key == "blog-abc123"
      assert f.severity == :warning
      assert f.metadata["unconsumed_age_s"] == 900
      assert f.metadata["slug"] == "blog"
    end

    test "does not fire when the token has been consumed" do
      assert [] =
               BootTokenStuck.findings(
                 [token(consumed_at: @now)],
                 @desired,
                 @none,
                 @no_swaps,
                 @now
               )
    end

    test "does not fire when the token is young (< 10 min)" do
      young = token(inserted_at: DateTime.shift(@now, minute: -2))
      assert [] = BootTokenStuck.findings([young], @desired, @none, @no_swaps, @now)
    end

    test "does not fire when the token is disabled" do
      assert [] =
               BootTokenStuck.findings(
                 [token(status: :disabled)],
                 @desired,
                 @none,
                 @no_swaps,
                 @now
               )
    end

    test "does not fire for a superseded deploy (token hash != current desired_version)" do
      stale = token(artifact_hash: "oldhash")
      assert [] = BootTokenStuck.findings([stale], @desired, @none, @no_swaps, @now)
    end

    test "does not fire when the project has no intent (unknown desired_version)" do
      assert [] = BootTokenStuck.findings([token([])], %{}, @none, @no_swaps, @now)
    end

    # B-105: the spam fix — a healthy, converged VM carrying an aging
    # unconsumed token is the refresher's reseal path, not a stuck bootstrap.
    test "does NOT fire when the VM is already bootstrapped (healthy + converged)" do
      bootstrapped = MapSet.new([{"p1", "server1"}])
      assert [] = BootTokenStuck.findings([token([])], @desired, bootstrapped, @no_swaps, @now)
    end

    test "still fires for a genuinely-stuck VM (not in the bootstrapped set) on a different server" do
      # server2 replica is NOT bootstrapped; server1 is.
      bootstrapped = MapSet.new([{"p1", "server1"}])
      stuck = token(server_name: "server2", vm_name: "blog-abc123-s2")

      assert [%Finding{scope_key: "blog-abc123-s2"}] =
               BootTokenStuck.findings([stuck], @desired, bootstrapped, @no_swaps, @now)
    end

    # B-105: dedup — the refresher accumulates several unconsumed rows per
    # VM; that must collapse to ONE finding, not dozens.
    test "collapses multiple stuck tokens for the same VM into one finding" do
      tokens = [
        token(inserted_at: DateTime.shift(@now, minute: -15)),
        token(inserted_at: DateTime.shift(@now, minute: -20)),
        token(inserted_at: DateTime.shift(@now, minute: -30))
      ]

      assert [%Finding{scope_key: "blog-abc123"}] =
               BootTokenStuck.findings(tokens, @desired, @none, @no_swaps, @now)
    end

    # B-132: the in-swap exclusion — a VM mid-swap legitimately carries an
    # unconsumed token; it must not fire even though it's old + not converged.
    test "does NOT fire when the {project, server} is mid-swap" do
      swapping = MapSet.new([{"p1", "server1"}])
      assert [] = BootTokenStuck.findings([token([])], @desired, @none, swapping, @now)
    end

    test "still fires for a stuck VM on a server with no swap in flight" do
      # server1 is mid-swap; the stuck token is on server2 (not swapping).
      swapping = MapSet.new([{"p1", "server1"}])
      stuck = token(server_name: "server2", vm_name: "blog-abc123-s2")

      assert [%Finding{scope_key: "blog-abc123-s2"}] =
               BootTokenStuck.findings([stuck], @desired, @none, swapping, @now)
    end
  end
end

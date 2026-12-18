defmodule OpsCenter.Infrastructure.PatroniDcsSyncParityTest do
  @moduledoc """
  B-1504 — the "Sync DCS config" task in the patroni role never ran, on any
  node, ever. Its leader check probed `http://127.0.0.1:8008/leader`, but
  Patroni's REST API binds `restapi.listen` to the WireGuard IP (see the
  B-164 comment on the neighbouring `wait_for` task), so the probe always
  failed — and `ignore_errors: true` made the permanent failure invisible:
  the play reported `ignored=1` and read like a tolerated blip rather than a
  dead feature. Meanwhile `bootstrap.dcs` only applies at cluster creation,
  so the DCS settings a template adds on an existing cluster were landing in
  `/etc/patroni/patroni.yml` and NOT in the running DCS.

  Same fencing logic as `OpsCenter.Infrastructure.CertbotFlagParityTest`:
  parse the real role file, fail the build if the regression reappears.
  """
  use ExUnit.Case, async: true

  @infra Path.expand("../../../infrastructure", __DIR__)
  @tasks Path.join(@infra, "roles/patroni/tasks/main.yml")

  test "no loopback 8008 probe remains in the patroni role tasks" do
    offenders =
      @tasks
      |> File.read!()
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.filter(fn {line, _i} -> String.contains?(line, "127.0.0.1:8008") end)

    assert offenders == [],
           "loopback probe(s) reintroduced at #{inspect(Enum.map(offenders, &elem(&1, 1)))} — " <>
             "Patroni's REST API binds the WireGuard IP, not 127.0.0.1 (B-164, B-1504)"
  end

  test "the leader check probes the WireGuard IP, like the wait_for above it" do
    lines = @tasks |> File.read!() |> String.split("\n")

    assert Enum.any?(
             lines,
             &String.contains?(&1, ~s(url: "http://{{ wireguard_ip }}:8008/leader"))
           ),
           "the leader-check uri must probe http://{{ wireguard_ip }}:8008/leader (B-1504)"
  end

  test "the in-shell DCS PATCH also targets the WireGuard IP" do
    lines = @tasks |> File.read!() |> String.split("\n")

    assert Enum.any?(lines, &String.contains?(&1, "'http://{{ wireguard_ip }}:8008/config'")),
           "the PATCH into the running DCS must hit the WireGuard IP too (B-1504)"
  end

  test "no ignore_errors is left in the role — real failures must fail the play" do
    offenders =
      @tasks
      |> File.read!()
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.filter(fn {line, _i} -> String.contains?(line, "ignore_errors") end)

    assert offenders == [],
           "ignore_errors at #{inspect(Enum.map(offenders, &elem(&1, 1)))} hides a dead " <>
             "task as ignored=1 (B-1504)"
  end

  test "the leader check carries the B-1504 comment explaining the trap" do
    lines = @tasks |> File.read!() |> String.split("\n")

    comment_idx =
      Enum.find_index(lines, &String.contains?(&1, "B-1504"))

    assert comment_idx, "no B-1504 comment in roles/patroni/tasks/main.yml"

    # The comment must sit immediately above the leader-check task it guards,
    # and say why loopback is wrong — not just name the ticket.
    block = lines |> Enum.slice(comment_idx, 8) |> Enum.join("\n")

    assert String.contains?(block, "Check if this node is the Patroni leader")
    assert String.contains?(block, "WireGuard")
  end
end

defmodule OpsCenter.ControlPlane.Convergers.PgBouncerPoolTest do
  @moduledoc """
  B-2252 — the fences that decide whether a wedged pool gets a pgbouncer
  restart. The interesting cases are the ones that must NOT restart anything.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.PgBouncerPool

  defp observed(counts, expected, visible? \\ true) do
    %{visible?: visible?, leader: "server5", counts: counts, expected: MapSet.new(expected)}
  end

  test "the 2026-10-24 shape: one host at 0 while peers serve is a divergence keyed by host" do
    obs =
      observed(%{{"example_app", "server5"} => 59, {"example_app", "server6"} => 50}, [
        {"example_app", "server4"}
      ])

    assert [d] = PgBouncerPool.diagnose_from(obs)
    assert d.server == "server4"
    assert d.databases == ["example_app"]
    assert PgBouncerPool.divergence_key(d) == {:pgbouncer_pool, "server4"}
  end

  test "a blind role never diagnoses — empty counts would accuse every host" do
    assert PgBouncerPool.diagnose_from(observed(%{}, [{"example_app", "server4"}], false)) == []
  end

  test "several hosts at once is a leader/mesh problem: no pooler restarts" do
    obs =
      observed(%{{"example_app", "server7"} => 50}, [
        {"example_app", "server4"},
        {"example_app", "server5"}
      ])

    assert PgBouncerPool.diagnose_from(obs) == []
  end

  test "zero everywhere (the leader refuses the DB) is not a pooler wedge" do
    assert PgBouncerPool.diagnose_from(observed(%{}, [{"example_app", "server4"}, {"example_app", "server5"}])) == []
  end

  test "an unreadable observation diagnoses nothing" do
    assert PgBouncerPool.diagnose_from(%{}) == []
  end

  test "ships authoritative, confirms for 5 minutes, and rate-limits per host" do
    assert PgBouncerPool.mode() == :authoritative
    assert PgBouncerPool.confirm_after_ms() == to_timeout(minute: 5)
    assert PgBouncerPool.rate_limit_ms() >= to_timeout(minute: 30)
  end
end

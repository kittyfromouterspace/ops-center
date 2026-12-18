defmodule OpsCenter.Domain.HealthCheckProbeIdTest do
  @moduledoc """
  B-867 — the upsert-by-stable-id mechanism, under its honest name.

  This was `consul_check_id` / `upsert_from_consul` until Consul was removed from
  the schema. It was never Consul-specific in practice: every non-null value in
  production is an `chat-c2s-<server>` id minted by `Xmpp.HealthProbe`, which
  adopted that action because it was the one keying on a stable string.

  The property that matters is the UPSERT: a probe runs on a schedule, so it must
  update its one row rather than append a row per tick. Nothing covered that
  before, which is how the generated migration's drop-and-add (blanking every id,
  and so breaking the identity) could have shipped unnoticed.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.HealthCheck

  defp probe(probe_id, status, output) do
    HealthCheck.upsert_by_probe_id(
      %{
        name: "chat-vm/server4",
        check_type: :http,
        status: status,
        output: output,
        checked_at: DateTime.truncate(DateTime.utc_now(), :second),
        probe_id: probe_id
      },
      authorize?: false
    )
  end

  defp count(probe_id) do
    HealthCheck
    |> Ash.read!(authorize?: false)
    |> Enum.count(&(&1.probe_id == probe_id))
  end

  test "a repeating probe updates its ONE row instead of appending per tick" do
    id = "chat-c2s-server4-#{System.unique_integer([:positive])}"

    assert {:ok, first} = probe(id, :passing, "ok")
    assert {:ok, second} = probe(id, :critical, "unreachable")

    assert first.id == second.id, "the upsert must reuse the row, not insert a new one"
    assert count(id) == 1
  end

  test "the upsert carries the new status and output through" do
    id = "chat-c2s-server5-#{System.unique_integer([:positive])}"

    {:ok, _} = probe(id, :passing, "ok")
    {:ok, updated} = probe(id, :critical, "chat-vm unreachable at 10.0.0.1:5222")

    assert updated.status == :critical
    assert updated.output =~ "unreachable"
  end

  test "distinct probe ids are distinct rows" do
    a = "chat-c2s-a-#{System.unique_integer([:positive])}"
    b = "chat-c2s-b-#{System.unique_integer([:positive])}"

    {:ok, ra} = probe(a, :passing, "ok")
    {:ok, rb} = probe(b, :passing, "ok")

    refute ra.id == rb.id
    assert count(a) == 1
    assert count(b) == 1
  end
end

defmodule OpsCenterWeb.Api.V1.Watch.PairingControllerTest do
  @moduledoc """
  B-3025: /api/v1/watch/pair/poll is a real long-poll. The controller is
  exercised directly (no endpoint/rate-limit plug needed) so the hold, wake-up
  and per-IP cap can be timed deterministically.
  """
  use OpsCenter.DataCase, async: false

  import Phoenix.ConnTest

  alias OpsCenter.Factory
  alias OpsCenter.Watch
  alias OpsCenter.Watch.PairingPollRegistry
  alias OpsCenterWeb.Api.V1.Watch.PairingController

  @hold_key :watch_pairing_poll_hold_ms
  @cap_key :watch_pairing_poll_max_per_ip
  @ip "127.0.0.1"

  setup do
    hold = Application.get_env(:ops_center, @hold_key)
    cap = Application.get_env(:ops_center, @cap_key)

    on_exit(fn ->
      restore(@hold_key, hold)
      restore(@cap_key, cap)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, value), do: Application.put_env(:ops_center, key, value)

  defp call_poll(poll_token) do
    conn =
      %{
        Plug.Test.conn(:post, "/api/v1/watch/pair/poll", %{"poll_token" => poll_token})
        | remote_ip: {127, 0, 0, 1}
      }

    PairingController.poll(conn, %{"poll_token" => poll_token})
  end

  defp wait_until(fun, attempts \\ 200)

  defp wait_until(fun, attempts) do
    cond do
      fun.() ->
        :ok

      attempts <= 0 ->
        flunk("condition never became true")

      true ->
        Process.sleep(5)
        wait_until(fun, attempts - 1)
    end
  end

  test "approval in another process unblocks a held poll within 100ms" do
    Application.put_env(:ops_center, @hold_key, 5_000)
    admin = Factory.create!(:admin)
    {:ok, pairing} = Watch.start_pairing()

    task = Task.async(fn -> call_poll(pairing.poll_token) end)

    wait_until(fn -> PairingPollRegistry.count(@ip) >= 1 end)

    started = System.monotonic_time(:millisecond)
    assert {:ok, device} = Watch.approve_pairing(pairing.code, admin, "phone approved")
    response = Task.await(task, 1_000)
    elapsed = System.monotonic_time(:millisecond) - started

    body = json_response(response, 200)
    assert body["status"] == "approved"
    assert body["token"] =~ "ocw_"
    assert body["device_id"] == device.id
    assert elapsed < 100, "approval took #{elapsed}ms to unblock the poll"
    assert PairingPollRegistry.count(@ip) == 0
  end

  test "an untouched pending poll holds for hold_ms and asks for an immediate retry" do
    Application.put_env(:ops_center, @hold_key, 50)
    {:ok, pairing} = Watch.start_pairing()

    started = System.monotonic_time(:millisecond)
    response = call_poll(pairing.poll_token)
    elapsed = System.monotonic_time(:millisecond) - started

    assert json_response(response, 200) == %{"status" => "pending", "retry_after_ms" => 0}
    assert elapsed >= 40, "poll held for only #{elapsed}ms"
    assert elapsed < 500, "poll held for #{elapsed}ms, longer than expected"
    assert PairingPollRegistry.count(@ip) == 0
  end

  test "the per-IP held-poll cap answers immediately past the cap" do
    Application.put_env(:ops_center, @hold_key, 2_000)
    Application.put_env(:ops_center, @cap_key, 1)
    admin = Factory.create!(:admin)
    {:ok, pairing} = Watch.start_pairing()

    tasks = for _ <- 1..2, do: Task.async(fn -> call_poll(pairing.poll_token) end)

    wait_until(fn -> PairingPollRegistry.count(@ip) >= 1 end)

    started = System.monotonic_time(:millisecond)
    immediate = call_poll(pairing.poll_token)
    elapsed = System.monotonic_time(:millisecond) - started

    assert json_response(immediate, 200)["status"] == "pending"
    assert elapsed < 100, "over-cap poll held for #{elapsed}ms"

    assert {:ok, _device} = Watch.approve_pairing(pairing.code, admin, "cap test")

    bodies = for task <- tasks, do: json_response(Task.await(task, 1_000), 200)
    assert Enum.any?(bodies, &(&1["status"] == "approved"))

    assert PairingPollRegistry.count(@ip) == 0
  end

  test "a missing poll token is still rejected without holding" do
    conn = Plug.Test.conn(:post, "/api/v1/watch/pair/poll", %{})

    assert %{"error" => "poll_token is required"} =
             json_response(PairingController.poll(conn, %{}), 422)
  end
end

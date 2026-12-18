defmodule OpsCenter.Agent.MobilePushTest do
  @moduledoc """
  B-160: the MobilePush dispatcher's contract — tier gating (:dashboard silent,
  :page high / :notify normal, recovery always quiet), the Expo batch pairing
  (100 per request, lock-step chunks), self-pruning on DeviceNotRegistered,
  and the never-raise guarantee (a failed Expo round-trip leaves rows
  untouched and the caller unharmed).

  The HTTP layer is stubbed through the `:push_devices_http_opts` config seam
  (a `Req.Test` plug merged into the dispatcher's `Req.post` options) — no
  test here can reach the real exp.host, even by accident.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.MobilePush
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.PushDevice
  alias OpsCenter.Factory

  @stub __MODULE__.ExpoStub
  @calls_key {__MODULE__, :expo_calls}

  setup do
    Application.put_env(:ops_center, :push_devices_http_opts, plug: {Req.Test, @stub})

    on_exit(fn ->
      Application.delete_env(:ops_center, :push_devices_http_opts)
    end)

    :ok
  end

  defp page_alert do
    struct(Alert, %{
      id: "alert-1",
      alert_type: :drift,
      severity: :critical,
      status: :active,
      service_name: "postgres",
      message: "replica fell behind",
      metadata: %{},
      first_failed_at: ~U[2026-10-26 10:00:00Z],
      resolved_at: nil
    })
  end

  defp warn_alert, do: %{page_alert() | severity: :warning}
  defp dashboard_alert, do: %{page_alert() | severity: :info}

  defp resolved_page_alert, do: %{page_alert() | resolved_at: ~U[2026-10-26 11:07:00Z], status: :resolved}

  # Delivery-mechanics tests register to an ADMIN: since B-2317 a push goes to
  # the alert's audience (admins + members of its projects), not every phone.
  # Who is in the audience is covered by AudienceTest and the B-2317 tests below.
  defp register_device!(token, attrs \\ %{}) do
    user = Factory.create!(:admin)

    do_register!(user, token, attrs)
  end

  defp do_register!(user, token, extra) do
    PushDevice
    |> Ash.Changeset.for_create(
      :register,
      Map.merge(
        %{expo_push_token: token, platform: :android, label: nil, user_id: user.id},
        Map.new(extra)
      ),
      authorize?: false
    )
    |> Ash.create!()
  end

  # One reply per submitted payload, chosen by that payload's token — the
  # dispatcher must pair results with submissions itself, so no test may rely
  # on read order.
  defp stub_expo(statuses \\ %{}) do
    Process.put(@calls_key, [])

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      payloads = Jason.decode!(raw)

      Process.put(
        @calls_key,
        Process.get(@calls_key, []) ++ [payloads]
      )

      replies =
        Enum.map(payloads, fn payload ->
          case Map.get(statuses, payload["to"], :ok) do
            :ok ->
              %{"status" => "ok", "id" => payload["to"]}

            :revoke ->
              %{
                "status" => "error",
                "id" => payload["to"],
                "message" => "The device is not a registered target.",
                "details" => %{"error" => "DeviceNotRegistered"}
              }
          end
        end)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{"data" => replies}))
    end)
  end

  defp call_count, do: length(Process.get(@calls_key, []))

  defp payloads, do: Process.get(@calls_key, [])

  test ":dashboard tier stays completely silent (no HTTP, no row changes)" do
    device = register_device!("ExponentPushToken[silent]")

    stub_expo()
    assert :ok = MobilePush.notify_alert(dashboard_alert())

    assert call_count() == 0

    reloaded = Ash.get!(PushDevice, device.id, authorize?: false)
    # last_seen untouched — only actual deliveries stamp it
    assert reloaded.last_seen_at == device.last_seen_at
  end

  test ":page tier sends high priority to every registered device" do
    _a = register_device!("ExponentPushToken[page-a]")
    _b = register_device!("ExponentPushToken[page-b]", platform: :ios)

    stub_expo()
    assert :ok = MobilePush.notify_alert(page_alert())

    assert call_count() == 1
    [batch] = payloads()
    assert length(batch) == 2

    by_token = Map.new(batch, &{&1["to"], &1})

    first = by_token["ExponentPushToken[page-a]"]

    assert first["priority"] == "high"
    assert first["title"] == "postgres — drift"
    assert first["body"] == "replica fell behind"
    assert first["channelId"] == "alerts"
    assert first["data"]["kind"] == "alert"
    assert first["data"]["tier"] == "page"

    assert by_token["ExponentPushToken[page-b]"]["data"]["tier"] == "page"
  end

  test ":notify tier pushes at normal priority" do
    register_device!("ExponentPushToken[notify-1]")
    stub_expo()

    assert :ok = MobilePush.notify_alert(warn_alert())

    [batch] = payloads()

    assert Enum.at(batch, 0)["priority"] == "normal"
    assert Enum.at(batch, 0)["data"]["tier"] == "notify"
  end

  test "recovery is a quiet push regardless of tier" do
    register_device!("ExponentPushToken[rec-1]")
    stub_expo()

    assert :ok = MobilePush.notify_recovery(resolved_page_alert())

    [batch] = payloads()
    payload = Enum.at(batch, 0)

    assert payload["priority"] == "normal"
    assert payload["title"] == "Resolved: postgres"
    assert payload["data"]["kind"] == "recovery"
    # 10:00 → 11:07 read out in copy
    assert payload["body"] == "down for 1 hours 7 minutes, resolved 11:07 UTC"
  end

  test "recovery for a :dashboard-tier alert is skipped" do
    register_device!("ExponentPushToken[rec-2]")
    stub_expo()

    dashboard_recovery = %{
      dashboard_alert()
      | resolved_at: ~U[2026-10-26 11:07:00Z],
        status: :resolved
    }

    assert :ok = MobilePush.notify_recovery(dashboard_recovery)
    assert call_count() == 0
  end

  test "batches over 100 devices are chunked in lock-step" do
    user = Factory.create!(:admin)

    tokens =
      for n <- 1..102,
          do: "ExponentPushToken[bulk-#{String.pad_leading(Integer.to_string(n), 3, "0")}]"

    for token <- tokens, do: do_register!(user, token, [])

    stub_expo()
    assert :ok = MobilePush.notify_alert(page_alert())

    assert call_count() == 2
    [first, second] = payloads()

    assert length(first) == 100
    assert length(second) == 2

    # The chunks cover every device exactly once — lock-step chunking, no
    # device duplicated or dropped at the boundary.
    submitted = MapSet.new(first ++ second, & &1["to"])
    assert MapSet.equal?(submitted, MapSet.new(tokens))

    # And every submitted device got a per-message answer slot: responses are
    # validated by token in the other tests, so here just the shape.
    assert Enum.all?(first ++ second, &Map.has_key?(&1, "to"))
  end

  test "DeviceNotRegistered soft-revokes that install; healthy ones get stamped" do
    dead = register_device!("ExponentPushToken[dead-install]")
    alive = register_device!("ExponentPushToken[live-install]")

    stub_expo(%{"ExponentPushToken[dead-install]" => :revoke})

    assert :ok = MobilePush.notify_alert(page_alert())

    assert Ash.get!(PushDevice, dead.id, authorize?: false).revoked_at

    reloaded = Ash.get!(PushDevice, alive.id, authorize?: false)
    assert reloaded.last_seen_at
    assert reloaded.revoked_at == nil
  end

  test "an Expo 500 leaves devices untouched and does not raise" do
    device = register_device!("ExponentPushToken[unscathed]")

    Req.Test.stub(@stub, fn conn ->
      Process.put(@calls_key, [1 | Process.get(@calls_key, [])])

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, Jason.encode!(%{"errors" => []}))
    end)

    assert :ok = MobilePush.notify_alert(page_alert())
    assert call_count() == 1

    reloaded = Ash.get!(PushDevice, device.id, authorize?: false)
    assert reloaded.last_seen_at == device.last_seen_at
    refute reloaded.revoked_at
  end

  test "an unexpected response shape is tolerated" do
    register_device!("ExponentPushToken[odd-shape]")

    Req.Test.stub(@stub, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "not-json")
    end)

    assert :ok = MobilePush.notify_alert(page_alert())
  end

  describe "notify_approval (B-2291)" do
    test "pings ADMIN devices only, at high priority, with kind=approval" do
      admin = Factory.create!(:admin)
      register_for!(admin, "ExponentPushToken[admin-pager]")
      register_for!(Factory.create!(:user), "ExponentPushToken[member-quiet]")

      stub_expo()

      assert :ok = MobilePush.notify_approval("gate card: fs_write", "coder is blocked on lf")

      assert call_count() == 1
      [batch] = payloads()

      assert length(batch) == 1
      payload = Enum.at(batch, 0)

      assert payload["to"] == "ExponentPushToken[admin-pager]"
      assert payload["priority"] == "high"
      assert payload["data"]["kind"] == "approval"
    end

    test "a fresh awaiting_approval proposal pings through the create hook" do
      admin = Factory.create!(:admin)
      register_for!(admin, "ExponentPushToken[hook-pager]")

      stub_expo()

      agent = %{
        platform_role: :mission_user,
        agent_principal: true,
        id: Ash.UUID.generate(),
        email: "ops-agent@example.org"
      }

      {:ok, _} =
        OpsCenter.Domain.ActionProposalCreate
        |> Ash.ActionInput.for_action(
          :propose,
          %{
            trigger_type: "alert",
            trigger_id: "alert-9",
            proposed_action: "acknowledge it",
            tool_name: "acknowledge_alert",
            tool_args: %{"alert_id" => Factory.create!(:alert).id}
          },
          actor: agent
        )
        |> Ash.run_action()

      assert call_count() == 1
      [batch] = payloads()
      payload = Enum.at(batch, 0)

      assert payload["data"]["kind"] == "approval"
      assert payload["title"] == "proposal: acknowledge_alert"
      assert payload["data"]["proposal_id"]
    end
  end

  defp register_for!(user, token) do
    PushDevice
    |> Ash.Changeset.for_create(
      :register,
      %{expo_push_token: token, platform: :android, label: nil, user_id: user.id},
      authorize?: false
    )
    |> Ash.create!()
  end
end

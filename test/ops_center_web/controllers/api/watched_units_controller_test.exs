defmodule OpsCenterWeb.Api.WatchedUnitsControllerTest do
  @moduledoc """
  B-824 — a host reads its own watch-list from the registry.

  The list used to be `@default_watched_units`, a hardcoded attribute in fusebox
  source, which meant adding one unit required redeploying the fleet daemon — and
  which was silently wrong the whole time (`meilisearch.service` was watched on
  no host while server6/7 carried real index data).
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.ManagedService

  @path "/api/internal/watched_units"
  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    :ok
  end

  defp authed(conn), do: put_req_header(conn, "authorization", "Bearer #{@token}")

  defp declare(attrs) do
    ManagedService.upsert_by_name(
      Map.merge(
        %{name: "svc-#{System.unique_integer([:positive])}", kind: :host_unit, hosts: []},
        attrs
      ),
      authorize?: false
    )
  end

  test "rejects without bearer token", %{conn: conn} do
    assert json_response(get(conn, "#{@path}/server4"), 401)
  end

  test "returns only :host_unit rows declared for THIS host", %{conn: conn} do
    host = "b824-host-#{System.unique_integer([:positive])}"
    other = "b824-other-#{System.unique_integer([:positive])}"

    declare(%{name: "meilisearch.service", kind: :host_unit, hosts: [host, other]})
    declare(%{name: "haproxy.service", kind: :host_unit, hosts: [host]})
    declare(%{name: "patroni.service", kind: :host_unit, hosts: [other]})
    # A pinned VM is not a systemd unit on the host — it must not leak in.
    declare(%{name: "chat-vm", kind: :pinned_vm, hosts: [host]})

    units = conn |> authed() |> get("#{@path}/#{host}") |> json_response(200) |> Map.get("units")

    assert units == ["haproxy.service", "meilisearch.service"]
  end

  test "a disabled row is not watched", %{conn: conn} do
    host = "b824-host-#{System.unique_integer([:positive])}"
    declare(%{name: "parked.service", kind: :host_unit, hosts: [host], enabled: false})

    units = conn |> authed() |> get("#{@path}/#{host}") |> json_response(200) |> Map.get("units")
    refute "parked.service" in units
  end

  test "an unknown host returns an empty list, NOT a 404", %{conn: conn} do
    # The caller must be able to tell "nothing declared for me" (watch nothing
    # extra) from "I could not ask" (fall back to the built-in set). A 404 would
    # blur those, and fusebox treats any non-200 as the second case.
    conn = conn |> authed() |> get("#{@path}/nobody-#{System.unique_integer([:positive])}")

    assert json_response(conn, 200)["units"] == []
  end
end

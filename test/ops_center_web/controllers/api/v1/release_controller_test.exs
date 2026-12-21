defmodule OpsCenterWeb.Api.V1.ReleaseControllerTest do
  @moduledoc """
  `GET /api/v1/release`: the release the channel last finished rolling out.
  Ansible's release_ref role reads it instead of a hand-moved pin.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Factory

  defp conn_for(user) do
    key = ApiKey.create!(user.id, %{label: "release-test"}, authorize?: false)

    put_req_header(
      build_conn(),
      "authorization",
      "Bearer " <> Ash.Resource.get_metadata(key, :plaintext_api_key)
    )
  end

  defp candidate(version, state, finished_at) do
    version
    |> then(&ReleaseCandidate.discover!(%{version: &1, tags: %{}}, authorize?: false))
    |> ReleaseCandidate.record!(%{state: state, finished_at: finished_at}, authorize?: false)
  end

  setup do
    %{conn: conn_for(Factory.create!(:admin))}
  end

  test "names the last release the channel finished rolling out", %{conn: conn} do
    candidate("v1.2.0", :done, ~U[2026-12-01 10:00:00.000000Z])
    candidate("v1.2.1", :done, ~U[2026-12-02 10:00:00.000000Z])
    candidate("v1.2.2", :rolled_back, ~U[2026-12-03 10:00:00.000000Z])
    candidate("v1.2.3", :awaiting_approval, nil)

    body = conn |> get(~p"/api/v1/release") |> json_response(200)
    assert body["release"] == "v1.2.1"
    assert body["finished_at"] =~ "2026-12-02"
  end

  test "404 with a null release when nothing was rolled out", %{conn: conn} do
    candidate("v1.2.3", :failed, nil)
    assert %{"release" => nil} = conn |> get(~p"/api/v1/release") |> json_response(404)
  end

  test "a plain member is refused, and no key at all is unauthorized" do
    candidate("v1.2.1", :done, ~U[2026-12-02 10:00:00.000000Z])

    assert :user
           |> Factory.create!()
           |> conn_for()
           |> get(~p"/api/v1/release")
           |> json_response(403)

    assert build_conn()
           |> put_req_header("accept", "application/json")
           |> get(~p"/api/v1/release")
           |> response(401)
  end
end

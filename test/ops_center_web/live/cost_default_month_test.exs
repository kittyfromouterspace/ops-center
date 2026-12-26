defmodule OpsCenterWeb.CostDefaultMonthTest do
  @moduledoc """
  B-5395: Cost opens on the month that can have numbers. A new installation
  has no stored month, so it opens on the current one; once a month has been
  stored it opens on the previous month, as before.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.CostAllocation.CostAllocation
  alias OpsCenter.CostAllocation.Period

  defp open(conn) do
    {:ok, view, _} = conn |> log_in_user(create_admin()) |> live("/cost-allocation")
    view
  end

  test "no stored month: the current month", %{conn: conn} do
    {:ok, current} = Period.resolve("current")
    view = open(conn)

    assert has_element?(view, "#cost-month", current.label)
    assert has_element?(view, "#cost-month-current.btn-primary")
  end

  test "a stored month: the previous month", %{conn: conn} do
    {:ok, previous} = Period.resolve("previous")

    {:ok, _} =
      CostAllocation.upsert(
        %{
          mission_group: "shop",
          period_start: previous.start_date,
          period_end: previous.end_date,
          monthly_cost_cents: 1200,
          currency: "EUR",
          cpu_seconds: 10,
          mem_footprint_mb: 512,
          read_bytes: 0,
          write_bytes: 0,
          source_snapshot_json: %{"share" => 1.0, "weight_basis" => "declared"}
        },
        authorize?: false
      )

    view = open(conn)

    assert has_element?(view, "#cost-month", previous.label)
    assert has_element?(view, "#cost-month-previous.btn-primary")
  end
end

defmodule OpsCenterWeb.HostSecurityFiltersTest do
  @moduledoc """
  B-5396: a filter on the host security page only took effect at the next
  10-second refresh, and two cards ("File Integrity", "Process Whitelist")
  were fixed text with nothing behind them.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenter.Security.EventHandler

  defp event(severity, message) do
    %{
      "source" => "falco",
      "host" => "host-b5396",
      "rule" => "b5396_probe",
      "severity" => severity,
      "message" => message,
      "timestamp" => "2026-12-26T10:00:00Z",
      "metadata" => %{}
    }
  end

  setup %{conn: conn} do
    EventHandler.ingest([
      event("critical", "b5396 critical event"),
      event("info", "b5396 info event")
    ])

    # The ingest is a cast; a call after it is handled after it.
    _ = EventHandler.last_falco_event_at()

    {:ok, view, _} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/host-security/host-b5396")

    %{view: view}
  end

  test "a filter applies at once", %{view: view} do
    assert render(view) =~ "b5396 info event"

    html = render_click(view, "filter_severity", %{"severity" => "critical"})
    assert html =~ "b5396 critical event"
    refute html =~ "b5396 info event"

    html = render_click(view, "clear_filters", %{})
    assert html =~ "b5396 info event"

    html = render_click(view, "filter_source", %{"source" => "no-such-source"})
    refute html =~ "b5396 critical event"
  end

  test "the overview has no fixed-text cards", %{conn: conn} do
    {:ok, _view, html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/host-security")

    refute html =~ "File Integrity"
    refute html =~ "Process Whitelist"
  end
end

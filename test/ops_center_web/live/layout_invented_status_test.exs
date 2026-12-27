defmodule OpsCenterWeb.LayoutInventedStatusTest do
  @moduledoc """
  B-5396: the shell showed status that no data stood behind: "Systems
  Nominal" and a green dot whatever the fleet's state, a "SEC-LVL" number, a
  made-up product version beside the real one, and "SYS::ACTIVE".
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory

  for {role, factory} <- [admin: :admin, mission_user: :user] do
    test "the shell shows no invented status to a #{role}", %{conn: conn} do
      user = Factory.create!(unquote(factory))
      {:ok, view, html} = conn |> log_in_user(user) |> live(~p"/security")

      for text <- [
            "Systems Nominal",
            "SEC-LVL",
            "Cyber Command",
            "v2.0",
            "SYS::ACTIVE",
            ">ONLINE<"
          ] do
        refute html =~ text, "the shell still shows #{text}"
      end

      # An always-green dot is a status too.
      refute has_element?(view, ".opscenter-app-header .cyber-status-dot")
      refute has_element?(view, ".opscenter-mobile-header .cyber-status-dot")
      # The real version stays.
      assert has_element?(view, "[data-running-version]")
    end
  end
end

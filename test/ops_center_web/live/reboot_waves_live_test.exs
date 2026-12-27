defmodule OpsCenterWeb.RebootWavesLiveTest do
  # B-3042: the reboot wave's monitoring surface renders the wave, every host's
  # state, and the durable abort reason.
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.RebootWave
  alias OpsCenter.Factory

  test "an empty fleet history says so", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/reboot-waves")
    # B-5395: in a sentence, with how a wave is started.
    assert has_element?(view, "#reboot-waves-empty", "No reboot wave has run yet.")
    assert has_element?(view, "#reboot-waves-empty", "start_reboot_wave")
  end

  test "shows an aborted wave's hosts and abort reason", %{conn: conn} do
    {:ok, _} =
      RebootWave.create_wave(
        %{
          target_key: "server4@7.0.0-44-generic,server6@7.0.0-44-generic",
          dry_run: false,
          status: :aborted,
          abort_reason: "server4: patroni_switchover_required",
          hosts: [
            %{
              "server" => "server6",
              "host_type" => "server",
              "state" => "done",
              "reason" => "running 7.0.0-44"
            },
            %{
              "server" => "server4",
              "host_type" => "server",
              "state" => "aborted",
              "reason" => "leader"
            },
            %{
              "server" => "server3",
              "host_type" => "vm",
              "state" => "excluded",
              "reason" => "vm_no_fusebox_executor"
            }
          ],
          started_by: "ops-agent"
        },
        authorize?: false
      )

    {:ok, _view, html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/reboot-waves")

    assert html =~ "ABORTED: server4: patroni_switchover_required"
    assert html =~ "server3"
    assert html =~ "excluded"
    assert html =~ "vm_no_fusebox_executor"
  end
end

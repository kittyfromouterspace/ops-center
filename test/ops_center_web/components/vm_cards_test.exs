defmodule OpsCenterWeb.VmCardsTest do
  @moduledoc "B-73: a list of VMs that could not be read is not an empty list."
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias OpsCenterWeb.VmCards

  test "a failed read says so and does not claim there are no VMs" do
    html = render_component(&VmCards.vm_cards/1, vms: :error, empty: [])

    assert html =~ ~s(id="vms-error")
    assert html =~ "could not be read"
    refute html =~ "No VMs"
  end
end

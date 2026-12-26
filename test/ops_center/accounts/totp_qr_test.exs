defmodule OpsCenter.Accounts.TotpQrTest do
  @moduledoc """
  The 2FA setup page renders the QR code with `raw/1` (the one `XSS.Raw`
  exemption in SecurityLive, see docs/security-sobelow-triage.md). That is
  safe only while the SVG holds nothing but the drawing: the account's address
  must end up in the QR modules, never in the markup.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Accounts.TOTP

  test "the QR markup carries no text from the address" do
    hostile = ~S|a"><script>alert(1)</script><img src=x onerror=alert(2)>@example.com|
    svg = TOTP.generate_qr_svg(TOTP.generate_secret(), hostile)

    assert svg =~ ~r/\A\s*(<\?xml[^>]*>\s*)?<svg\b/
    refute svg =~ "<script"
    refute svg =~ "alert"
    refute svg =~ "onerror"
    refute svg =~ "example.com"

    # Nothing but drawing elements.
    tags =
      ~r/<\s*([a-zA-Z]+)/
      |> Regex.scan(svg)
      |> Enum.map(&List.last/1)
      |> Enum.uniq()
      |> Enum.sort()

    assert tags -- ["path", "rect", "svg"] == []
  end
end

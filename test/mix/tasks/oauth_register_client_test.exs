defmodule Mix.Tasks.OpsCenter.Oauth.RegisterClientTest do
  @moduledoc """
  B-5092: `--skip-consent` marks a first-party client, and re-running
  without it turns the skip off again.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.OpsCenter.Oauth.RegisterClient
  alias OpsCenter.Accounts.OauthClient

  require Ash.Query

  defp find(name) do
    OauthClient
    |> Ash.Query.filter(client_name: name)
    |> Ash.read_one!(authorize?: false)
  end

  defp run(args), do: capture_io(fn -> RegisterClient.run(args) end)

  test "--skip-consent sets the flag; a re-run without it clears it" do
    out =
      run(~w(agents --redirect-uri https://ops.example.org/agents/auth/ops_center/callback --skip-consent))

    assert out =~ "skipped (first-party)"
    assert find("agents").skip_consent

    run(~w(agents --redirect-uri https://ops.example.org/agents/auth/ops_center/callback))
    refute find("agents").skip_consent
  end

  test "a client registered without the flag asks for consent" do
    out = run(~w(plain --redirect-uri https://x.example/cb))
    assert out =~ "asked"
    refute find("plain").skip_consent
  end
end

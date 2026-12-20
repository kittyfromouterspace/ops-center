defmodule OpsCenter.Mailer.DisabledAdapterTest do
  @moduledoc """
  An installation without a mail provider must still boot and run: mail is
  dropped with a log line instead of crashing the caller. The log names the
  subject only, never a recipient address (personal data).
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Swoosh.Email

  alias OpsCenter.Mailer.DisabledAdapter

  test "deliver/2 succeeds without sending and logs the subject, not the recipient" do
    email =
      new()
      |> to("person@example.com")
      |> from("ops@example.com")
      |> subject("Reset your password")

    log =
      capture_log(fn ->
        assert {:ok, %{id: "mail-disabled"}} = DisabledAdapter.deliver(email, [])
      end)

    assert log =~ "mail disabled"
    assert log =~ "Reset your password"
    refute log =~ "person@example.com"
  end

  test "runtime.exs falls back to the secret store instead of raising" do
    runtime = File.read!(Path.expand("../../../config/runtime.exs", __DIR__))

    refute runtime =~ "Missing environment variable `POSTMARK_SERVER_TOKEN`"
    assert runtime =~ "OpsCenter.Mailer.Provider.from_env"

    assert %{mailer: [adapter: OpsCenter.Mailer.SecretStoreAdapter]} =
             OpsCenter.Mailer.Provider.from_env(%{})
  end
end

defmodule OpsCenter.ErrorTextTest do
  @moduledoc "B-5396: one plain line from an Ash error, for flashes and form messages."
  use ExUnit.Case, async: true

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Unknown.UnknownError
  alias OpsCenter.ErrorText

  test "a string stays as it is" do
    assert ErrorText.plain("already there") == "already there"
  end

  test "field errors are named, with a label where one is given" do
    error =
      Ash.Error.to_error_class([
        InvalidAttribute.exception(field: :memory_mb, message: "must be 1 or more"),
        InvalidAttribute.exception(field: :health_path, message: "must start with /")
      ])

    assert ErrorText.plain(error) == "Memory mb must be 1 or more; Health path must start with /"

    assert ErrorText.plain(error, %{memory_mb: "Memory"}) ==
             "Memory must be 1 or more; Health path must start with /"
  end

  test "message variables are filled in" do
    error =
      InvalidAttribute.exception(
        field: :port,
        message: "must be at most %{max}",
        vars: [max: 65_535]
      )

    assert ErrorText.plain(error) == "Port must be at most 65535"
  end

  test "an error returned as a string by a generic action comes back as that string" do
    error = Ash.Error.to_error_class(UnknownError.exception(error: "set_cron refused: no path"))
    assert ErrorText.plain(error) == "set_cron refused: no path"
  end

  test "an error with no message of its own loses its bread crumbs" do
    error =
      Ash.Error.Invalid.NoSuchInput.exception(
        input: :nope,
        bread_crumbs: ["Error returned from: X.y"]
      )

    refute ErrorText.plain(error) =~ "Bread Crumbs"
    assert ErrorText.plain(error) =~ "nope"
  end

  test "a refusal by policy does not print the policy" do
    assert ErrorText.plain(%Ash.Error.Forbidden{}) == "You are not allowed to do that."
  end

  test "anything else gives a fixed sentence, never inspect output" do
    assert ErrorText.plain(%RuntimeError{message: "boom\n  (stack)"}) == "boom"
    assert ErrorText.plain({:weird, self()}) == "Something went wrong. Check the OpsCenter log."
  end
end

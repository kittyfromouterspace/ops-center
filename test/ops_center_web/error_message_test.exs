defmodule OpsCenterWeb.ErrorMessageTest do
  @moduledoc "B-5399: errors become sentences; nothing is shown through inspect."
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Ash.Error.Changes.InvalidAttribute
  alias OpsCenterWeb.ErrorMessage

  test "a string is shown as it is" do
    assert ErrorMessage.message("The host did not answer.") == "The host did not answer."
  end

  test "a forbidden error" do
    assert ErrorMessage.message(%Ash.Error.Forbidden{}) == "You are not allowed to do this."
  end

  test "an invalid error names the field and what is wrong" do
    error =
      Ash.Error.to_error_class(InvalidAttribute.exception(field: :env_var_name, message: "must be upper case"))

    assert ErrorMessage.message(error) == "Env var name must be upper case."
  end

  test "several errors are joined" do
    error =
      Ash.Error.to_error_class([
        InvalidAttribute.exception(
          field: :port,
          message: "must be less than %{max}",
          vars: [max: 65_536]
        ),
        InvalidAttribute.exception(field: :name, message: "is required")
      ])

    message = ErrorMessage.message(error)
    assert message =~ "Port must be less than 65536."
    assert message =~ "Name is required."
  end

  test "known reasons have their own sentence" do
    assert ErrorMessage.message(:not_found) == "Not found."
    assert ErrorMessage.message(:timeout) == "The request timed out. Try again."
    assert ErrorMessage.message(:nodedown) == "The host agent is not reachable."
    assert ErrorMessage.message({:error, :forbidden}) == "You are not allowed to do this."
  end

  test "an unknown atom is put into words" do
    assert ErrorMessage.message(:vm_not_running) == "Vm not running."
  end

  test "anything else gets a general sentence, and the detail goes to the log" do
    log =
      capture_log(fn ->
        message = ErrorMessage.message({:badrpc, {:EXIT, %{secret: "x"}}})
        assert message == "Something went wrong. The details are in the server log."
        refute message =~ "badrpc"
      end)

    assert log =~ "badrpc"
  end

  test "flash/2 prefixes what was being done" do
    assert ErrorMessage.message(:timeout, "Draining the server failed") ==
             "Draining the server failed: the request timed out. Try again."
  end
end

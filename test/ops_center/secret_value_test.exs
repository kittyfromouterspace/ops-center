defmodule OpsCenter.SecretValueTest do
  @moduledoc """
  B-5116: a PEM key (SSH deploy key, TLS key) pasted into the secrets form
  must reach the app byte for byte usable: a textarea sends CRLF, and the old
  single-line field stripped the line breaks entirely.
  """
  use ExUnit.Case, async: true

  import OpsCenter.Test.FakePem, only: [openssh_key: 0]

  alias OpsCenter.SecretValue

  test "a PEM key sent with CRLF gets LF line endings" do
    key = openssh_key()
    assert SecretValue.normalize(String.replace(key, "\n", "\r\n")) == {:ok, key}
  end

  test "a PEM key whose line breaks were stripped is refused" do
    collapsed = String.replace(openssh_key(), "\n", "")
    assert SecretValue.normalize(collapsed) == {:error, :pem_without_line_breaks}
  end

  test "an ordinary value is stored exactly as given" do
    for value <- ["p@ss word ", "line1\r\nline2", "{\"a\":1}"] do
      assert SecretValue.normalize(value) == {:ok, value}
    end
  end
end

defmodule OpsCenter.Domain.SecretPrivateKeyTest do
  @moduledoc """
  B-5143: a private key pasted through a single-line form field loses its line
  breaks (a textarea sends CRLF); OpenSSH refuses both. Every secret write goes
  through `set_secret`, which stores such a key repaired. Other values are
  stored as given.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Test.FakePem

  defp stored(service, key) do
    {:ok, %{encrypted_value: enc}} =
      Secret.get_by_service_and_key(service, key, authorize?: false)

    OpsCenter.Vault.decrypt!(enc)
  end

  test "a collapsed key is stored repaired" do
    key = FakePem.openssh_key()

    :ok =
      Secret.set_secret("b5143", "collapsed", String.replace(key, "\n", " "), nil, authorize?: false)

    assert stored("b5143", "collapsed") == key
  end

  test "a CRLF key is stored repaired, also on update" do
    key = FakePem.openssh_key()
    :ok = Secret.set_secret("b5143", "crlf", "old", nil, authorize?: false)

    :ok =
      Secret.set_secret("b5143", "crlf", String.replace(key, "\n", "\r\n"), nil, authorize?: false)

    assert stored("b5143", "crlf") == key
  end

  test "a value that is not a private key is stored byte for byte" do
    value = "line one\r\nno trailing newline"
    :ok = Secret.set_secret("b5143", "plain", value, nil, authorize?: false)
    assert stored("b5143", "plain") == value
  end
end

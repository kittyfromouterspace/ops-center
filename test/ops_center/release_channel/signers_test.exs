defmodule OpsCenter.ReleaseChannel.SignersTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ReleaseChannel.Signers

  # Throwaway public keys made for this test; fingerprints from `ssh-keygen -l`.
  @key1 "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYnyNXuN2yKMbjZU3bPtMvCR6rb3o8ByOoB/3DHp/Ka"
  @fp1 "SHA256:FmUjiHjrh6w1/mD6MDekBypACHFXeWn/pgUu4eTFI1k"
  @key2 "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHL2YFOcogI5pHY1eiRmuQTUqOC4Jdq1DsCHnKAfq0/+"
  @fp2 "SHA256:wGCnlFlDjfYAG0psWpa0SU+GQONtc20rMJ5jqAWoiMo"

  test "parses principals, options and keys, with ssh-keygen's fingerprints" do
    text = """
    # release keys
    releases@example namespaces="git" #{@key1} comment

    second@example #{@key2}
    """

    assert {:ok,
            [
              %{principal: "releases@example", fingerprint: @fp1},
              %{principal: "second@example", fingerprint: @fp2}
            ]} = Signers.parse(text)
  end

  test "empty text or only comments is no signers" do
    assert {:error, :no_signers} = Signers.parse("")
    assert {:error, :no_signers} = Signers.parse("# nothing\n\n")
    assert {:error, :no_signers} = Signers.parse(nil)
  end

  test "a line without a usable key is refused, naming the line" do
    assert {:error, {:bad_line, 2}} =
             Signers.parse("a@example #{@key1}\nb@example ssh-ed25519 not-base64!!\n")

    assert {:error, {:bad_line, 1}} = Signers.parse("just-a-principal\n")
  end

  test "a key whose blob does not match its type is refused" do
    # an ed25519 type with an RSA-shaped blob header
    blob = Base.encode64(<<0, 0, 0, 7, "ssh-rsa", 1, 2, 3>>)
    assert {:error, {:bad_line, 1}} = Signers.parse("a@example ssh-ed25519 #{blob}\n")
  end

  test "a private key is refused outright" do
    assert {:error, :private_key} =
             Signers.parse("-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n")
  end
end

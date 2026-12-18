defmodule OpsCenter.Vault.KeyringTest do
  use ExUnit.Case, async: true

  alias Cloak.Ciphers.AES.GCM
  alias OpsCenter.Vault.Keyring

  @k1 Base.encode64(:binary.copy(<<1>>, 32))
  @k2 Base.encode64(:binary.copy(<<2>>, 32))

  test "the first entry is the default cipher; the rest decrypt only" do
    assert [
             default: {GCM, tag: "AES.GCM.V2", key: k2},
             retired_1: {GCM, tag: "AES.GCM.V1", key: k1}
           ] = Keyring.ciphers!("V2:#{@k2}, V1:#{@k1}")

    assert k2 == :binary.copy(<<2>>, 32)
    assert k1 == :binary.copy(<<1>>, 32)
  end

  test "a single entry is just the default" do
    assert [default: {_, tag: "AES.GCM.V1", key: _}] = Keyring.ciphers!("V1:#{@k1}")
  end

  test "malformed keyrings refuse to load, and never echo key material" do
    for bad <- [
          "",
          " , ",
          "V1",
          "V1:notbase64!!",
          "V1:#{Base.encode64("short")}",
          "bad label:#{@k1}"
        ] do
      error = assert_raise ArgumentError, fn -> Keyring.ciphers!(bad) end
      refute error.message =~ @k1
    end

    assert_raise ArgumentError, ~r/repeats a label/, fn ->
      Keyring.ciphers!("V1:#{@k1},V1:#{@k2}")
    end

    assert_raise ArgumentError, ~r/same key/, fn -> Keyring.ciphers!("V1:#{@k1},V2:#{@k1}") end
  end

  test "ciphertext_tag/1 reads the tag Cloak writes" do
    assert Keyring.ciphertext_tag(OpsCenter.Vault.encrypt!("x")) == "AES.GCM.V1"
    assert Keyring.ciphertext_tag(<<1, 3, "abc", "rest">>) == "abc"
    assert Keyring.ciphertext_tag("plain") == nil
    assert Keyring.ciphertext_tag(nil) == nil
  end

  test "OpsCenter.Vault.init/1 swaps in the keyring ciphers when one is configured" do
    assert {:ok, config} =
             OpsCenter.Vault.init(keyring: "V2:#{@k2},V1:#{@k1}", ciphers: [default: :legacy])

    assert [default: {_, tag: "AES.GCM.V2", key: _}, retired_1: _] = config[:ciphers]

    assert {:ok, [keyring: nil, ciphers: [default: :legacy]]} =
             OpsCenter.Vault.init(keyring: nil, ciphers: [default: :legacy])
  end
end

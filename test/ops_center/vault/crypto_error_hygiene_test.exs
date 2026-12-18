defmodule OpsCenter.Vault.CryptoErrorHygieneTest do
  @moduledoc """
  B-3095: an Erlang `:crypto` exception carries the key in its call arguments
  (the failing NIF frame of the stacktrace). OpsCenter.Vault must surface a
  sanitized error instead, so no crash report, log line or RPC error built
  from it can print key material.
  """
  use ExUnit.Case, async: false

  alias Cloak.Ciphers.AES.GCM
  alias OpsCenter.Vault

  # 31 bytes: :crypto rejects the key size and raises with the key in its args.
  @bad_key :binary.copy(<<0xA7>>, 31)

  setup do
    {:ok, config} = Cloak.Vault.read_config(Vault.Config)

    bad =
      Keyword.put(config, :ciphers, default: {GCM, tag: "AES.GCM.T", key: @bad_key})

    # The config table is owned (protected) by the vault process: write it from there.
    put = fn cfg ->
      :sys.replace_state(Vault, fn st -> Cloak.Vault.save_config(Vault.Config, cfg) && st end)
    end

    put.(bad)
    on_exit(fn -> put.(config) end)
    :ok
  end

  defp report(fun) do
    fun.()
    flunk("expected a crypto failure")
  rescue
    e -> {e, Exception.format(:error, e, __STACKTRACE__)}
  end

  defp leaks?(text) do
    :binary.match(text, @bad_key) != :nomatch or
      String.contains?(text, inspect(@bad_key)) or
      String.contains?(text, inspect(@bad_key, binaries: :as_binaries, limit: :infinity))
  end

  test "raw :crypto would leak the key (guards the premise)" do
    {_e, text} = report(fn -> GCM.encrypt("x", tag: "T", key: @bad_key) end)
    assert leaks?(text)
  end

  test "encrypt!/decrypt! raise a sanitized error without key bytes" do
    {e, text} = report(fn -> Vault.encrypt!("secret value") end)
    assert %Vault.CryptoError{} = e
    refute leaks?(text)

    {e, text} =
      report(fn -> Vault.decrypt!(<<1, 9, "AES.GCM.T", :binary.copy(<<0>>, 40)::binary>>) end)

    assert %Vault.CryptoError{} = e
    refute leaks?(text)
  end

  test "encrypt/decrypt return a sanitized error tuple" do
    assert {:error, %Vault.CryptoError{} = e} = Vault.encrypt("secret value")
    refute leaks?(Exception.message(e) <> inspect(e))
  end
end

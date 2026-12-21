defmodule OpsCenter.Release.ReleaseSignersTest do
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.Release.Bootstrap

  @signers ~s(releases@example namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYnyNXuN2yKMbjZU3bPtMvCR6rb3o8ByOoB/3DHp/Ka\n)
  @fp "SHA256:FmUjiHjrh6w1/mD6MDekBypACHFXeWn/pgUu4eTFI1k"

  test "stores the operator's signers and reports fingerprints only" do
    {result, io} = with_io(fn -> Bootstrap.set_release_signers(@signers) end)

    assert {:ok, [@fp]} = result
    assert io =~ "release signers set: releases@example #{@fp}"
    refute io =~ "AAAAC3"
    assert ReleaseChannel.get().allowed_signers =~ "AAAAC3"
  end

  test "the same signers again change nothing" do
    with_io(fn -> Bootstrap.set_release_signers(@signers) end)
    {result, io} = with_io(fn -> Bootstrap.set_release_signers(@signers) end)
    assert {:ok, [@fp]} = result
    assert io =~ "release signers unchanged"
  end

  test "text that does not parse is refused and the stored signers stay" do
    with_io(fn -> Bootstrap.set_release_signers(@signers) end)
    {result, _} = with_io(fn -> Bootstrap.set_release_signers("garbage") end)
    assert {:error, _} = result
    assert ReleaseChannel.get().allowed_signers =~ "AAAAC3"
  end
end

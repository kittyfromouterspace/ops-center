defmodule OpsCenter.Vault.ReencryptTest do
  # Not async: it starts a second, named vault process.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Vault.Keyring
  alias OpsCenter.Vault.Reencrypt

  defmodule RotatedVault do
    @moduledoc false
    use Cloak.Vault, otp_app: :ops_center
  end

  # Writes tag V1 under a DIFFERENT key: what an old-era row looks like.
  defmodule ForeignVault do
    @moduledoc false
    use Cloak.Vault, otp_app: :ops_center
  end

  # The test suite's CLOAK_KEY (config/test.exs) is the V1 key.
  @v1 "tw0wUg3IY5rglYDyudVy90TyAbFUHsDGQuxsQsNWRHk="
  @v2 Base.encode64(:binary.copy(<<7>>, 32))

  setup do
    Application.put_env(:ops_center, RotatedVault, ciphers: Keyring.ciphers!("V2:#{@v2},V1:#{@v1}"))

    start_supervised!(RotatedVault)

    Application.put_env(:ops_center, ForeignVault,
      ciphers: Keyring.ciphers!("V1:#{Base.encode64(:binary.copy(<<9>>, 32))}")
    )

    start_supervised!(ForeignVault)
    :ok
  end

  test "rewrites V1 ciphertexts under the new default key without touching updated_at" do
    :ok = set("svc", "k", "the-value")
    before = read("svc", "k")
    assert Keyring.ciphertext_tag(before.encrypted_value) == "AES.GCM.V1"

    dry = Reencrypt.run(vault: RotatedVault)
    assert dry.default_tag == "AES.GCM.V2"
    assert dry.columns["secrets.encrypted_value"].would_rewrite >= 1
    assert read("svc", "k").encrypted_value == before.encrypted_value

    report = Reencrypt.run(vault: RotatedVault, dry_run: false)
    assert report.columns["secrets.encrypted_value"].rewritten >= 1
    assert report.columns["secrets.encrypted_value"].failed == 0

    rotated = read("svc", "k")
    assert Keyring.ciphertext_tag(rotated.encrypted_value) == "AES.GCM.V2"
    assert {:ok, "the-value"} = RotatedVault.decrypt(rotated.encrypted_value)
    assert rotated.updated_at == before.updated_at

    # Idempotent: a second pass finds nothing left to do.
    again = Reencrypt.run(vault: RotatedVault, dry_run: false)
    assert again.columns["secrets.encrypted_value"].rewritten == 0
  end

  test "a row no key can read is counted as failed, left alone, and nothing raises" do
    :ok = set("svc", "foreign", "x")
    row = read("svc", "foreign")
    foreign_ct = ForeignVault.encrypt!("written-under-another-key")

    OpsCenter.Repo.query!("UPDATE secrets SET encrypted_value = $1 WHERE id = $2", [
      foreign_ct,
      Ecto.UUID.dump!(row.id)
    ])

    report = Reencrypt.run(vault: RotatedVault, dry_run: false)
    assert report.columns["secrets.encrypted_value"].failed == 1
    assert read("svc", "foreign").encrypted_value == foreign_ct
  end

  # A new place that stores Vault ciphertext must also be added to
  # Reencrypt's column list, or a rotation would strand it on the old key.
  test "every module that writes vault ciphertext is covered by a Reencrypt column" do
    writers =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ ~r/Vault\.encrypt!?\(/))
      |> Enum.reject(&String.starts_with?(&1, "lib/ops_center/vault/"))
      |> Enum.sort()

    assert writers == [
             "lib/ops_center/control_plane/capability_grants.ex",
             "lib/ops_center/control_plane/secrets.ex",
             "lib/ops_center/domain/secret.ex"
           ]

    assert Reencrypt.columns() == [
             "secrets.encrypted_value",
             "capability_grants.token_sealed",
             "vm_boot_tokens.sealed_bundle"
           ]
  end

  defp set(service, key, value) do
    case Secret.set_secret(service, key, value, "reencrypt test", authorize?: false) do
      :ok -> :ok
      {:ok, _} -> :ok
    end
  end

  defp read(service, key), do: Secret.get_by_service_and_key!(service, key, authorize?: false)
end

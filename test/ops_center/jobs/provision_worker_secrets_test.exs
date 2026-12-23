defmodule OpsCenter.Jobs.ProvisionWorkerSecretsTest do
  @moduledoc """
  B-5108 (repairs B-1448 SEC-09): the secrets ProvisionWorker generates are
  stored encrypted, a re-run reuses them, and a failure stops provisioning.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Jobs.ProvisionWorker

  require Ash.Query

  @slug "b5108_app"
  @keys ~w(db_password secret_key_base token_signing_secret cloak_key release_cookie)

  defp secret(key) do
    Secret
    |> Ash.Query.filter(service == ^@slug and key == ^key)
    |> Ash.read_one!(authorize?: false)
  end

  test "secrets are stored encrypted and decrypt to the values used" do
    assert {:ok, values} = ProvisionWorker.ensure_project_secrets(@slug)

    for key <- @keys do
      value = Map.fetch!(values, String.to_existing_atom(key))
      row = secret(key)

      assert row, "no #{key} secret stored"
      refute row.encrypted_value == value, "#{key} is stored in plaintext"
      assert {:ok, ^value} = OpsCenter.Vault.decrypt(row.encrypted_value)
    end
  end

  test "bindings map the secrets to the app's env vars" do
    assert {:ok, _} = ProvisionWorker.ensure_project_secrets(@slug)

    bound =
      ContainerBinding
      |> Ash.Query.filter(project_slug == ^@slug)
      |> Ash.read!(authorize?: false)
      |> Enum.map(&{&1.env_var_name, &1.secret_key})
      |> Enum.sort()

    assert bound == [
             {"CLOAK_KEY", "cloak_key"},
             {"DB_PASSWORD", "db_password"},
             {"RELEASE_COOKIE", "release_cookie"},
             {"SECRET_KEY_BASE", "secret_key_base"},
             {"TOKEN_SIGNING_SECRET", "token_signing_secret"}
           ]
  end

  test "a re-run reuses the stored secrets instead of rotating them" do
    assert {:ok, first} = ProvisionWorker.ensure_project_secrets(@slug)
    assert {:ok, second} = ProvisionWorker.ensure_project_secrets(@slug)
    assert first == second
  end

  test "a secret that cannot be decrypted stops provisioning" do
    # What the pre-repair worker left behind: plaintext in encrypted_value.
    Secret
    |> Ash.Changeset.for_create(:create, %{
      service: @slug,
      key: "db_password",
      encrypted_value: "plaintext"
    })
    |> Ash.create!(authorize?: false)

    assert {:error, {:undecryptable_secret, "db_password"}} =
             ProvisionWorker.ensure_project_secrets(@slug)
  end

  # B-15: Phoenix's cookie store needs a secret_key_base of at least 64 bytes.
  describe "secret_key_base length" do
    test "a new project's key is at least 64 bytes" do
      assert {:ok, %{secret_key_base: skb}} = ProvisionWorker.ensure_project_secrets(@slug)
      assert byte_size(skb) >= 64
    end

    test "an existing too-short key is replaced; the other secrets are kept" do
      short = String.duplicate("s", 43)
      :ok = put_secret("secret_key_base", short)
      :ok = put_secret("token_signing_secret", short)

      assert {:ok, values} = ProvisionWorker.ensure_project_secrets(@slug)

      assert byte_size(values.secret_key_base) >= 64
      assert {:ok, stored} = OpsCenter.Vault.decrypt(secret("secret_key_base").encrypted_value)
      assert stored == values.secret_key_base
      # Only secret_key_base has a length rule; nothing else is rotated.
      assert values.token_signing_secret == short

      # The new key is kept on the next run.
      assert {:ok, again} = ProvisionWorker.ensure_project_secrets(@slug)
      assert again.secret_key_base == values.secret_key_base
    end

    test "an existing key of 64 bytes or more is kept" do
      long = String.duplicate("k", 64)
      :ok = put_secret("secret_key_base", long)
      assert {:ok, %{secret_key_base: ^long}} = ProvisionWorker.ensure_project_secrets(@slug)
    end
  end

  defp put_secret(key, value) do
    case Secret.set_secret(@slug, key, value, "test", authorize?: false) do
      :ok -> :ok
      {:ok, _} -> :ok
    end
  end
end

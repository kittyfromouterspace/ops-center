defmodule OpsCenter.Vault.Reencrypt do
  @moduledoc """
  B-3077: rewrite every vault ciphertext that is not under the default key.

  Step 3 of the key rotation in `OpsCenter.Vault.Keyring`. It reads each
  encrypted column, decrypts the rows whose tag is not the default one, and
  writes them back encrypted with the default key.

  Two properties matter more than speed:

    * **It never touches `updated_at`.** A Secret's config-hash fingerprint is
      its id plus `updated_at`, so changing that would schedule a config
      restart for every project bound to the secret. Rewriting only the
      ciphertext changes nothing the reconciler watches.
    * **Each write is compare-and-swap** (`WHERE id = $1 AND col = $old`). A row
      someone rewrote in the meantime is skipped and counted, never clobbered.

  `dry_run: true` (the default) only counts rows per tag.
  """

  alias OpsCenter.Repo
  alias OpsCenter.Vault.Keyring

  # Every column that holds an OpsCenter.Vault ciphertext. The queries are
  # literals on purpose: no table or column name is interpolated into SQL.
  @columns [
    %{
      name: "secrets.encrypted_value",
      select: "SELECT id, encrypted_value FROM secrets WHERE encrypted_value IS NOT NULL",
      update: "UPDATE secrets SET encrypted_value = $1 WHERE id = $2 AND encrypted_value = $3"
    },
    %{
      name: "capability_grants.token_sealed",
      select: "SELECT id, token_sealed FROM capability_grants WHERE token_sealed IS NOT NULL",
      update: "UPDATE capability_grants SET token_sealed = $1 WHERE id = $2 AND token_sealed = $3"
    },
    %{
      name: "vm_boot_tokens.sealed_bundle",
      select: "SELECT id, sealed_bundle FROM vm_boot_tokens WHERE sealed_bundle IS NOT NULL",
      update: "UPDATE vm_boot_tokens SET sealed_bundle = $1 WHERE id = $2 AND sealed_bundle = $3"
    }
  ]

  @doc "The encrypted columns this module covers."
  def columns, do: Enum.map(@columns, & &1.name)

  @doc """
  Returns `%{default_tag: tag, columns: %{name => %{tags: %{tag => n}, rewritten: n, failed: n, raced: n}}}`.
  `failed` rows could not be decrypted with any key in the keyring; they are left as they are.
  """
  def run(opts \\ []) do
    vault = Keyword.get(opts, :vault, OpsCenter.Vault)
    dry_run? = Keyword.get(opts, :dry_run, true)
    default_tag = Keyring.ciphertext_tag(vault.encrypt!("reencrypt-probe"))

    columns =
      Map.new(@columns, fn col ->
        {col.name, reencrypt_column(col, vault, default_tag, dry_run?)}
      end)

    %{default_tag: default_tag, dry_run: dry_run?, columns: columns}
  end

  # The SQL is one of the module-attribute literals above, never built from input.
  # sobelow_skip ["SQL.Query"]
  defp reencrypt_column(col, vault, default_tag, dry_run?) do
    %{rows: rows} = Repo.query!(col.select)
    tags = Enum.frequencies_by(rows, fn [_id, ct] -> Keyring.ciphertext_tag(ct) || "untagged" end)
    stale = Enum.reject(rows, fn [_id, ct] -> Keyring.ciphertext_tag(ct) == default_tag end)
    base = %{tags: tags, rewritten: 0, failed: 0, raced: 0}

    if dry_run? do
      Map.put(base, :would_rewrite, length(stale))
    else
      Enum.reduce(stale, base, fn [id, ct], acc ->
        case rewrap(vault, ct) do
          {:ok, new_ct} ->
            %{num_rows: n} = Repo.query!(col.update, [new_ct, id, ct])

            if n == 1,
              do: Map.update!(acc, :rewritten, &(&1 + 1)),
              else: Map.update!(acc, :raced, &(&1 + 1))

          :error ->
            Map.update!(acc, :failed, &(&1 + 1))
        end
      end)
    end
  end

  # Decrypt then encrypt under the default key, or :error. Two traps, both hit
  # in production on 2026-11-25:
  #
  #   * Cloak's decrypt returns {:ok, :error} (not {:error, _}) when a row's
  #     tag matches a key but authentication fails, i.e. it was written under a
  #     different key with the same tag. Only a binary plaintext counts.
  #   * :crypto raises with its call arguments, and those include the KEY.
  #     encrypt!(:error) crashed the first run and printed the new key to the
  #     rpc caller. Nothing raised here may propagate: the rescue discards the
  #     exception and its stacktrace.
  defp rewrap(vault, ct) do
    with {:ok, plain} when is_binary(plain) <- vault.decrypt(ct),
         {:ok, new_ct} when is_binary(new_ct) <- vault.encrypt(plain) do
      {:ok, new_ct}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end

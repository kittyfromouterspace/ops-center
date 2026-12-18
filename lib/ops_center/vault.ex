defmodule OpsCenter.Vault do
  @moduledoc """
  The Cloak vault for every encrypted value ops_center stores.

  `:keyring` (from `CLOAK_KEYS`, see `OpsCenter.Vault.Keyring`) replaces the
  single-key `:ciphers` config when set, so the key can be rotated (B-3077).

  ## Error hygiene (B-3095)

  An Erlang `:crypto` exception carries the key in the arguments of its
  failing NIF frame, so a crash report, log line or RPC error built from it
  prints key material. Every encrypt/decrypt entry point here rescues such
  failures and surfaces `OpsCenter.Vault.CryptoError` instead: it names the
  operation and the exception type, never arguments, and is raised from a
  fresh stacktrace. Cloak's own configuration errors pass through unchanged.
  The vault process (which holds the keys in its config) runs with the
  `:sensitive` flag, so its state and stack stay out of process inspection.
  """
  use Cloak.Vault, otp_app: :ops_center

  alias OpsCenter.Vault.Keyring

  defmodule CryptoError do
    @moduledoc "A sanitized vault crypto failure: no arguments, no key material."
    defexception [:op, :kind]

    @impl true
    def message(%{op: op, kind: kind}), do: "vault #{op} failed (#{kind}); details withheld so no key material is logged"
  end

  @impl GenServer
  def init(config) do
    Process.flag(:sensitive, true)

    case Keyword.get(config, :keyring) do
      ring when is_binary(ring) and ring != "" ->
        {:ok, Keyword.put(config, :ciphers, Keyring.ciphers!(ring))}

      _ ->
        {:ok, config}
    end
  end

  @impl Cloak.Vault
  def encrypt(plaintext) do
    super(plaintext)
  rescue
    e -> {:error, sanitize!(:encrypt, e)}
  end

  @impl Cloak.Vault
  def encrypt!(plaintext) do
    super(plaintext)
  rescue
    e -> raise sanitize!(:encrypt, e)
  end

  @impl Cloak.Vault
  def encrypt(plaintext, label) do
    super(plaintext, label)
  rescue
    e -> {:error, sanitize!(:encrypt, e)}
  end

  @impl Cloak.Vault
  def encrypt!(plaintext, label) do
    super(plaintext, label)
  rescue
    e -> raise sanitize!(:encrypt, e)
  end

  @impl Cloak.Vault
  def decrypt(ciphertext) do
    super(ciphertext)
  rescue
    e -> {:error, sanitize!(:decrypt, e)}
  end

  @impl Cloak.Vault
  def decrypt!(ciphertext) do
    super(ciphertext)
  rescue
    e -> raise sanitize!(:decrypt, e)
  end

  # Cloak's own errors (missing cipher, vault not started, invalid config,
  # failed authentication) carry no key and callers match on them: re-raise
  # those as they are. Anything else (ErlangError from :crypto, a
  # FunctionClauseError with the key in its args, ...) is replaced.
  defp sanitize!(op, %mod{} = e) do
    case Module.split(mod) do
      ["Cloak" | _] -> reraise_cloak(e)
      _ -> %CryptoError{op: op, kind: inspect(mod)}
    end
  end

  defp reraise_cloak(e), do: raise(e)
end

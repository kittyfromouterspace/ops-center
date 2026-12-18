defmodule OpsCenter.Vault.Keyring do
  @moduledoc """
  B-3077: Cloak key rotation without an outage.

  `CLOAK_KEYS` holds every key the vault may need, as one value:

      V2:<base64 32-byte key>,V1:<base64 32-byte key>

  The FIRST entry is the default: it encrypts everything new. Every entry
  decrypts. Each label becomes the cipher tag `"AES.GCM.<label>"`, and Cloak
  picks the decrypting key by the tag written into the ciphertext. The
  original `CLOAK_KEY` wrote tag `"AES.GCM.V1"`, so the key it held must keep
  label `V1`.

  It is one value because rotation must never pass through a half-written
  state. Two variables changed one after the other could boot a replica whose
  default key nothing else can read.

  Rotation (runbook `secret-rotation.md`):

    1. `CLOAK_KEYS=V1:old,V2:new` (old key stays default, every replica learns new).
    2. `CLOAK_KEYS=V2:new,V1:old` (new becomes default; a replica still on step 1
       can already read what it writes).
    3. `OpsCenter.Release.reencrypt_vault(dry_run: false)` (rewrite V1 ciphertexts).
    4. `CLOAK_KEYS=V2:new` once the dry run reports no V1 rows.

  Unset `CLOAK_KEYS` keeps the single-key `CLOAK_KEY` config from runtime.exs.
  """

  @label ~r/\A[A-Za-z0-9_]{1,16}\z/
  # Cloak cipher names are atoms; a fixed set keeps labels from minting atoms.
  @retired_names [:retired_1, :retired_2, :retired_3, :retired_4]

  @doc """
  Parse a keyring string into Cloak `:ciphers` config. Raises on anything
  malformed: a vault that boots on a key it was not meant to have is worse
  than one that refuses to boot.
  """
  @spec ciphers!(String.t()) :: keyword()
  def ciphers!(keyring) when is_binary(keyring) do
    entries =
      keyring
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&parse_entry!/1)

    if entries == [], do: raise(ArgumentError, "CLOAK_KEYS is set but holds no keys")

    labels = Enum.map(entries, &elem(&1, 0))

    if length(Enum.uniq(labels)) != length(labels) do
      raise ArgumentError, "CLOAK_KEYS repeats a label: #{Enum.join(labels, ",")}"
    end

    keys = Enum.map(entries, &elem(&1, 1))

    if length(Enum.uniq(keys)) != length(keys) do
      raise ArgumentError, "CLOAK_KEYS holds the same key under two labels"
    end

    if length(entries) > length(@retired_names) + 1 do
      raise ArgumentError, "CLOAK_KEYS holds more than #{length(@retired_names) + 1} keys"
    end

    [{default_label, default_key} | rest] = entries

    [default: cipher(default_label, default_key)] ++
      (rest
       |> Enum.zip(@retired_names)
       |> Enum.map(fn {{label, key}, name} -> {name, cipher(label, key)} end))
  end

  @doc "The Cloak tag a keyring label writes into ciphertexts."
  @spec tag(String.t()) :: String.t()
  def tag(label), do: "AES.GCM." <> label

  @doc """
  The tag at the head of a Cloak ciphertext, or `nil` when the binary is not
  one. Cloak writes `<<1, byte_size(tag), tag::binary, ...>>` for short tags.
  """
  @spec ciphertext_tag(binary() | nil) :: String.t() | nil
  def ciphertext_tag(<<1, len, rest::binary>>) when len < 128 and byte_size(rest) >= len do
    binary_part(rest, 0, len)
  end

  def ciphertext_tag(_), do: nil

  defp parse_entry!(entry) do
    with [label, b64] <- String.split(entry, ":", parts: 2),
         true <- Regex.match?(@label, label),
         {:ok, key} <- Base.decode64(String.trim(b64)),
         32 <- byte_size(key) do
      {label, key}
    else
      _ ->
        raise ArgumentError,
              "CLOAK_KEYS entry is not LABEL:<base64 32-byte key> (label #{label_of(entry)})"
    end
  end

  # Never echo key material into an error, only the label part.
  defp label_of(entry), do: entry |> String.split(":", parts: 2) |> hd() |> String.slice(0, 16)

  defp cipher(label, key), do: {Cloak.Ciphers.AES.GCM, tag: tag(label), key: key}
end

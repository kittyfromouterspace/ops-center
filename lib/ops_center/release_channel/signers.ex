defmodule OpsCenter.ReleaseChannel.Signers do
  @moduledoc """
  B-4874: the installation's allowed-signers text (OpenSSH `allowed_signers`
  format, the same file as `release-signers`), parsed only to check it and to
  show fingerprints. The builder hands the text to `git verify-tag`; this
  module never decides whether a signature is good.

  A line is `principal [options] keytype base64 [comment]`. Options may hold
  quoted spaces (`namespaces="git"`), so the key is found as the first token
  that names a known key type and is followed by a blob of that type.
  """

  @key_types ~w(
    ssh-ed25519 sk-ssh-ed25519@openssh.com ssh-rsa
    ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521
    sk-ecdsa-sha2-nistp256@openssh.com
  )

  @type signer :: %{principal: String.t(), key_type: String.t(), fingerprint: String.t()}

  @spec parse(String.t() | nil) ::
          {:ok, [signer()]} | {:error, :no_signers | :private_key | {:bad_line, pos_integer()}}
  def parse(text) when is_binary(text) do
    if String.contains?(text, "PRIVATE KEY") do
      {:error, :private_key}
    else
      text
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reject(fn {line, _} -> skip?(line) end)
      |> Enum.reduce_while([], fn {line, n}, acc ->
        case parse_line(line) do
          {:ok, signer} -> {:cont, [signer | acc]}
          :error -> {:halt, {:error, {:bad_line, n}}}
        end
      end)
      |> case do
        {:error, _} = err -> err
        [] -> {:error, :no_signers}
        signers -> {:ok, Enum.reverse(signers)}
      end
    end
  end

  def parse(_), do: {:error, :no_signers}

  @doc "Fingerprints only, for display. Empty when the text does not parse."
  @spec fingerprints(String.t() | nil) :: [String.t()]
  def fingerprints(text) do
    case parse(text) do
      {:ok, signers} -> Enum.map(signers, & &1.fingerprint)
      _ -> []
    end
  end

  defp skip?(line) do
    trimmed = String.trim(line)
    trimmed == "" or String.starts_with?(trimmed, "#")
  end

  defp parse_line(line) do
    [principal | rest] = String.split(String.trim(line), ~r/\s+/)
    find_key(principal, rest)
  end

  defp find_key(_principal, []), do: :error

  defp find_key(principal, [type, blob | _]) when type in @key_types do
    with {:ok, raw} <- Base.decode64(blob),
         true <- blob_type(raw) == type do
      fingerprint = "SHA256:" <> Base.encode64(:crypto.hash(:sha256, raw), padding: false)
      {:ok, %{principal: principal, key_type: type, fingerprint: fingerprint}}
    else
      _ -> :error
    end
  end

  defp find_key(principal, [_ | rest]), do: find_key(principal, rest)

  defp blob_type(<<len::32, type::binary-size(len), _::binary>>), do: type
  defp blob_type(_), do: nil
end

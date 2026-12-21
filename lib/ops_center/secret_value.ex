defmodule OpsCenter.SecretValue do
  @moduledoc """
  B-5116: shapes a secret value entered in the secrets form before it is
  stored.

  A PEM block (an SSH deploy key, a TLS key) must keep its line breaks, or
  OpenSSH and OpenSSL refuse it. A browser textarea sends CRLF, and the old
  single-line field stripped the breaks entirely. So a PEM value gets LF line
  endings, and a PEM whose body has no line breaks at all is refused rather
  than stored broken. Every other value is passed on exactly as given.

  The secret's string argument trims surrounding whitespace when it is
  stored, so a key loses its final newline; whoever writes it to a key file
  adds one (the build agent does).
  """

  @pem_block ~r/-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END \1-----/s

  @spec normalize(String.t()) :: {:ok, String.t()} | {:error, :pem_without_line_breaks}
  def normalize(value) when is_binary(value) do
    if Regex.match?(@pem_block, value) do
      text = value |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")
      [_block, _label, body] = Regex.run(@pem_block, text)

      if String.contains?(String.trim(body), "\n") do
        {:ok, text}
      else
        {:error, :pem_without_line_breaks}
      end
    else
      {:ok, value}
    end
  end

  @doc "What the form says when `normalize/1` refuses a value."
  @spec error_message(:pem_without_line_breaks) :: String.t()
  def error_message(:pem_without_line_breaks),
    do:
      "This key lost its line breaks, so SSH and TLS would refuse it. " <>
        "Paste it again with its line breaks, as in the key file."
end

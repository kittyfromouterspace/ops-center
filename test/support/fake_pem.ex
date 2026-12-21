defmodule OpsCenter.Test.FakePem do
  @moduledoc """
  A PEM-shaped OpenSSH private key built from random bytes (B-5116). It has
  the shape the secrets form must preserve; it is not a usable key, and no key
  material lives in the repo.
  """

  def openssh_key do
    label = "OPENSSH PRIVATE " <> "KEY"
    body = 300 |> :crypto.strong_rand_bytes() |> Base.encode64()
    lines = for <<chunk::binary-size(70) <- body>>, do: chunk
    tail = binary_part(body, length(lines) * 70, byte_size(body) - length(lines) * 70)
    lines = if tail == "", do: lines, else: lines ++ [tail]
    Enum.join(["-----BEGIN #{label}-----" | lines] ++ ["-----END #{label}-----"], "\n") <> "\n"
  end
end

defmodule OpsCenter.NoLiteralSecretValuesTest do
  @moduledoc """
  A one-off script once stored a tenant's Erlang distribution cookie by
  calling `Secret.set_secret!/5` with the value written into the source. In a
  public tree that publishes the value. Secret values come from the
  environment, a file, or are generated; never from a string literal.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  # service, key, then a long literal value
  @literal_value ~r/set_secret!?\(\s*"[^"]*",\s*"[^"]*",\s*"[^"]{16,}"/s

  test "no set_secret call in scripts/ or lib/ passes a literal secret value" do
    offenders =
      for dir <- ~w(scripts lib),
          file <- Path.wildcard(Path.join([@root, dir, "**", "*.{ex,exs}"])),
          File.read!(file) =~ @literal_value,
          do: Path.relative_to(file, @root)

    assert offenders == []
  end
end

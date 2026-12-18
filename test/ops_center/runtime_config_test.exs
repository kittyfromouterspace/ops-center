defmodule OpsCenter.RuntimeConfigTest do
  @moduledoc """
  B-4844: no Erlang cookie may fall back to a value baked into the source.
  A well-known default cookie means anyone who can reach a distribution port
  can run code on the node.
  """
  use ExUnit.Case, async: true

  @runtime File.read!(Path.expand("../../config/runtime.exs", __DIR__))

  test "no *_COOKIE env var has a literal fallback" do
    refute @runtime =~ ~r/get_env\("[A-Z_]*COOKIE"\)\s*\|\|\s*"/
    refute @runtime =~ "fusebox_secret"
  end

  test "prod refuses to boot without FUSEBOX_COOKIE" do
    assert @runtime =~ "Missing environment variable `FUSEBOX_COOKIE`"
  end
end

defmodule OpsCenterWeb.AuthorizeBypassAnnotationTest do
  @moduledoc """
  B-4847: the web layer acts for a signed-in user or an authenticated API
  caller, so an Ash call there should normally pass `actor:` and let the
  resource policy decide. A deliberate bypass (`authorize?: false`) is allowed
  only with a `# authz: <reason>` comment on the same line or within the
  #{3} lines above it, so every bypass is a reviewed decision.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../lib/ops_center_web", __DIR__)
  @window 3

  test "every authorize?: false under lib/ops_center_web carries an # authz: reason" do
    offenders =
      @root
      |> Path.join("**/*.{ex,exs,heex}")
      |> Path.wildcard()
      |> Enum.flat_map(&unannotated/1)

    assert offenders == [],
           "un-annotated authorize?: false (pass actor: or add `# authz: <reason>`):\n" <>
             Enum.join(offenders, "\n")
  end

  test "the scanner flags an un-annotated bypass and accepts an annotated one" do
    bad = ["x = 1", "Ash.read(Foo, authorize?: false)"]
    good = ["# authz: system read", "Ash.read(Foo, authorize?: false)"]
    assert offending_lines(bad) == [2]
    assert offending_lines(good) == []
  end

  defp unannotated(path) do
    rel = Path.relative_to(path, Path.expand("../..", @root))

    path
    |> File.read!()
    |> String.split("\n")
    |> offending_lines()
    |> Enum.map(&"#{rel}:#{&1}")
  end

  defp offending_lines(lines) do
    indexed = lines |> Enum.with_index(1) |> Map.new(fn {l, i} -> {i, l} end)

    for {i, line} <- Enum.sort(indexed),
        String.contains?(line, "authorize?: false"),
        not annotated?(indexed, i),
        do: i
  end

  defp annotated?(indexed, i) do
    Enum.any?(max(i - @window, 1)..i, fn j ->
      String.contains?(Map.get(indexed, j, ""), "# authz:")
    end)
  end
end

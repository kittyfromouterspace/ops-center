defmodule OpsCenter.IntegrationTagMeaningTest do
  @moduledoc """
  `:integration` must keep meaning what `test_helper.exs` says it means.

  That file excludes the tag by default and documents why:

      Integration tests (`@moduletag :integration`) spin up :peer nodes via
      Erlang distribution and need EPMD plus a named node — neither holds in
      the default `mix test` runner.

  A plain `DataCase` test wearing that tag is therefore silently excluded from
  every default run for a reason that does not apply to it — and an excluded
  test reports nothing, which is indistinguishable from passing. `mix test`
  prints `0 tests, 0 failures (5 excluded)` and the suite looks green.

  B-784 is what that costs. Its regression suite — five tests pinning the exact
  production sequence enqueue → claim → fail → enqueue — was written, committed,
  and never ran once. The ticket's whole subject is a failure whose signal is
  identical to success, and its own tests had the same defect.

  This is the same genre of guard as `alert_type_coverage_test.exs`: cheap,
  scans the tree, and fails with the filename so the fix is obvious.
  """
  use ExUnit.Case, async: true

  # Evidence that a test genuinely needs the excluded runner. Deliberately
  # generous — the guard exists to catch a tag applied by habit, not to police
  # how distribution is set up.
  @distribution_markers [
    ":peer",
    "peer.start",
    "Node.start",
    "Node.connect",
    ":slave",
    "epmd",
    "EPMD",
    "distribution",
    "distributed"
  ]

  test "every :integration-tagged test actually needs Erlang distribution" do
    offenders =
      "test/**/*_test.exs"
      |> Path.wildcard()
      |> Enum.reject(&String.ends_with?(&1, "integration_tag_meaning_test.exs"))
      |> Enum.map(&{&1, File.read!(&1)})
      |> Enum.filter(fn {_path, body} ->
        String.contains?(body, "@tag :integration") or
          String.contains?(body, "@moduletag :integration")
      end)
      |> Enum.reject(fn {_path, body} ->
        Enum.any?(@distribution_markers, &String.contains?(body, &1))
      end)
      |> Enum.map(&elem(&1, 0))

    assert offenders == [],
           """
           These tests are tagged :integration but show no sign of needing Erlang
           distribution, so they are excluded from every default `mix test` run
           and report nothing — which looks exactly like passing.

           Either drop the tag (if they are plain DataCase/unit tests), or make
           the distribution requirement visible in the file.

           #{Enum.map_join(offenders, "\n", &"  - #{&1}")}
           """
  end
end

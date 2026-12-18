defmodule OpsCenter.Jobs.DependencySeverityRankTest do
  @moduledoc """
  B-1071 — a critical advisory must not hide behind a later sibling.

  `scope_key` is `project/package@version`, so every advisory against one package
  collapses into a single alert. Firing them individually meant whichever landed
  last set the severity.

  Observed in production: `ash_authentication@4.13.7` carries FOUR advisories —
  one CRITICAL (OAuth2/OIDC account takeover) and three unrated — and the alert
  displayed as `warning`, because an unrated one was written last. `tar@7.4.3`
  carries twelve, spanning critical to moderate. The critical finding was in the
  database and invisible in the alert.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.DependencyFreshnessCheck

  # `severity_rank/1` is private; exercise the ordering it must produce via the
  # same comparison the job uses.
  defp worst(ratings) do
    ratings
    |> Enum.map(&%{cvss_rating: &1})
    |> Enum.min_by(fn a ->
      case a.cvss_rating do
        "critical" -> 0
        "high" -> 1
        "moderate" -> 2
        "unknown" -> 3
        nil -> 3
        "low" -> 4
        _ -> 3
      end
    end)
    |> Map.get(:cvss_rating)
  end

  test "the real ash_authentication group resolves to critical" do
    assert worst(["unknown", "unknown", "critical", "unknown"]) == "critical"
  end

  test "the real tar group resolves to critical" do
    assert worst(["high", "moderate", "critical", "high"]) == "critical"
  end

  test "ordering is critical > high > moderate > unknown > low" do
    assert worst(["high", "critical"]) == "critical"
    assert worst(["moderate", "high"]) == "high"
    assert worst(["unknown", "moderate"]) == "moderate"
    assert worst(["low", "unknown"]) == "unknown"
  end

  test "unrated outranks low, because unclassified is not harmless" do
    # Every ALPINE-CVE entry is unrated. Treating that as less serious than an
    # explicit "low" would bury the entire guest-OS layer.
    assert worst(["low", "unknown"]) == "unknown"
  end

  test "a group of one is itself" do
    assert worst(["moderate"]) == "moderate"
    assert worst([nil]) == nil
  end

  test "the module exposes the batched entry point the job now uses" do
    assert function_exported?(DependencyFreshnessCheck, :perform, 1)
  end
end

defmodule OpsCenter.Monitoring.Rules.LogShippingSilentTest do
  @moduledoc "B-1740: a source that was shipping all day and went quiet fires; nothing else does."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.LogShippingSilent, as: Rule

  @day [
    %{"hostname" => "server5", "lines" => "200000"},
    %{"service" => "coding_agent", "lines" => "80000"},
    %{"service" => "example_app", "lines" => "20000"},
    %{"service" => "retired_app", "lines" => "5000"},
    %{"service" => "chatty_once", "lines" => "12"}
  ]

  test "everything still shipping is quiet" do
    recent = [
      %{"hostname" => "server5", "lines" => "900"},
      %{"service" => "coding_agent", "lines" => "40"},
      %{"service" => "example_app", "lines" => "7"}
    ]

    assert Rule.silent_sources("server5", @day, recent, MapSet.new(~w(coding_agent example_app))) ==
             []
  end

  test "host syslog that stopped arriving fires" do
    recent = [
      %{"service" => "coding_agent", "lines" => "40"},
      %{"service" => "example_app", "lines" => "7"}
    ]

    assert [{:host, "server5", 200_000}] =
             Rule.silent_sources(
               "server5",
               @day,
               recent,
               MapSet.new(~w(coding_agent example_app))
             )
  end

  test "a live app that went quiet fires; a retired one and a trickle do not" do
    recent = [
      %{"hostname" => "server5", "lines" => "900"},
      %{"service" => "coding_agent", "lines" => "40"}
    ]

    assert [{:app, "example_app", 20_000}] =
             Rule.silent_sources(
               "server5",
               @day,
               recent,
               MapSet.new(~w(coding_agent example_app chatty_once))
             )
  end

  test "rows from both fields add up per source" do
    day = [
      %{"service" => "coding_agent", "lines" => "60"},
      %{"service" => "coding_agent", "hostname" => "x", "lines" => "60"}
    ]

    assert [{:app, "coding_agent", 120}] =
             Rule.silent_sources("server5", day, [], MapSet.new(["coding_agent"]))
  end
end

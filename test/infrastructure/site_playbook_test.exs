defmodule OpsCenter.Infrastructure.SitePlaybookTest do
  @moduledoc """
  A full `site.yml` run reconciles every core host's firewall, the db voter
  included: the voter gets the minimal (sentinel) ruleset, never the full
  server ruleset with fc-bridge, VM and HAProxy rules.
  """
  use ExUnit.Case, async: true

  @site Path.expand("../../infrastructure/playbooks/site.yml", __DIR__)

  defp plays, do: YamlElixir.read_from_file!(@site)

  defp nftables_play?(play) do
    Enum.any?(play["roles"] || [], fn
      "nftables" -> true
      %{"role" => "nftables"} -> true
      _ -> false
    end)
  end

  defp template(play),
    do: get_in(play, ["vars", "nftables_conf_template"]) || "nftables.conf.j2"

  test "a play applies the minimal nftables ruleset to db_voters" do
    voter_plays =
      Enum.filter(plays(), &(nftables_play?(&1) and &1["hosts"] == "db_voters"))

    assert [play] = voter_plays
    assert template(play) == "nftables-sentinel.conf.j2"
    assert "nftables" in play["tags"]
    assert play["become"] == true
  end

  test "no play applies the full server ruleset to db_voters" do
    for play <- plays(), nftables_play?(play), template(play) == "nftables.conf.j2" do
      refute play["hosts"] =~ "db_voters"
      refute play["hosts"] =~ "core"
      refute play["hosts"] == "all"
    end
  end
end

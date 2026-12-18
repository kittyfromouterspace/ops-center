defmodule OpsCenter.Monitoring.Rules.MeilisearchMemoryHighTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh, as: Rule

  @gib 1024 * 1024 * 1024
  @total 62 * @gib

  defp stats(available_gib, meili_gib),
    do: {:ok, %{available: round(available_gib * @gib), total: @total, meili_rss: round(meili_gib * @gib)}}

  describe "finding/2 (pure decision core — host available memory)" do
    test "quiet with ample available memory, even when Meili RSS is huge (evictable cache)" do
      # The dedicated search host: 40 GiB Meili RSS but 36 GiB available → no fire.
      assert Rule.finding("server6", stats(36, 40)) == []
    end

    test "warning when available < 12% of total" do
      # ~7 GiB available on a 62 GiB host = ~11.3% → warning.
      assert [%{severity: :warning, scope_key: "server6"} = f] =
               Rule.finding("server6", stats(7, 42))

      assert f.message =~ "available"
      assert f.metadata["mem_available_bytes"] == 7 * @gib
    end

    test "critical when available < 6% of total" do
      # ~3 GiB available on 62 GiB = ~4.8% → critical (anon nearly filled RAM).
      assert [%{severity: :critical}] = Rule.finding("server6", stats(3, 44))
    end

    test ":unknown (fusebox unreachable) emits nothing — FuseboxPeerUnreachable owns that" do
      assert Rule.finding("server1", :unknown) == []
    end

    test "host not running Meili (rss 0) emits nothing" do
      assert Rule.finding("server1", {:ok, %{available: 1 * @gib, total: @total, meili_rss: 0}}) ==
               []
    end

    test "guards against a bogus zero total (no divide-by-zero)" do
      assert Rule.finding("server1", {:ok, %{available: 0, total: 0, meili_rss: 5 * @gib}}) == []
    end
  end

  describe "consumer_clause/4 — who holds the memory" do
    test "a tiny Meili on a full host points at the VMs (server6, 2026-10-21)" do
      clause = Rule.consumer_clause(4 * @gib, 62 * @gib, 30 * 1024 * 1024, 0.0)
      assert clause =~ "pressure is from VMs"
    end

    test "a Meili holding most of the used memory is still named" do
      clause = Rule.consumer_clause(4 * @gib, 62 * @gib, 40 * @gib, 40.0)
      assert clause =~ "Meili RSS 40.0 GiB"
    end
  end

  describe "memory pressure (PSI) gate" do
    # The probe's real output on server6, 2026-10-21: 3.7 GiB of 62.6 available,
    # Meili 38 MiB, PSI some avg60 0.00.
    @server6 "3857808 65611644\n38896\n0.00\n"

    test "parses the real probe output, PSI included" do
      assert {:ok, %{available: _, total: _, meili_rss: _, psi_some_avg60: +0.0}} =
               Rule.parse_mem(@server6)
    end

    test "server6: below the critical fraction, but nothing is stalling, so nothing fires" do
      assert Rule.finding("server6", Rule.parse_mem(@server6)) == []
    end

    test "the same host with real stalls fires" do
      {:ok, stats} = Rule.parse_mem(@server6)

      assert [%{severity: :critical} = f] =
               Rule.finding("server6", {:ok, %{stats | psi_some_avg60: 4.2}})

      assert f.metadata["psi_some_avg60"] == 4.2
    end

    test "no PSI line (older kernel) falls back to the fraction alone" do
      {:ok, stats} = Rule.parse_mem("3857808 65611644\n38896\n")
      assert stats.psi_some_avg60 == nil
      assert [_] = Rule.finding("server6", {:ok, stats})
    end
  end
end

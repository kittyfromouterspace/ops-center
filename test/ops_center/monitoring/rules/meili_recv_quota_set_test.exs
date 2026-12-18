defmodule OpsCenter.Monitoring.Rules.MeiliRecvQuotaSetTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeiliRecvQuotaSet

  @gib 1024 * 1024 * 1024

  defp row(datasets), do: %{server_name: "server4", datasets: datasets}

  test "a quota on the recv base is flagged with the fix (server4, 2026-09-29)" do
    [f] =
      MeiliRecvQuotaSet.findings_for(
        row([
          %{"name" => "rpool", "quota_bytes" => nil, "available_bytes" => 210 * @gib},
          %{
            "name" => "rpool/meili_recvbase",
            "quota_bytes" => 320 * @gib,
            "available_bytes" => 23 * @gib
          }
        ])
      )

    assert f.scope_key == "server4/rpool/meili_recvbase"
    assert f.severity == :warning
    assert f.message =~ "320.0 GiB"
    assert f.message =~ "zfs set quota=none rpool/meili_recvbase"
  end

  test "no quota, or a quota on another dataset, is not this rule's business" do
    assert [] =
             MeiliRecvQuotaSet.findings_for(
               row([
                 %{"name" => "rpool/meili_recvbase", "quota_bytes" => nil},
                 %{"name" => "rpool/postgres", "quota_bytes" => 100 * @gib}
               ])
             )

    assert [] = MeiliRecvQuotaSet.findings_for(%{server_name: "server3", datasets: nil})
  end

  test "is registered with the monitoring registry" do
    assert MeiliRecvQuotaSet in OpsCenter.Monitoring.Registry.rules()
  end
end

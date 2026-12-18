defmodule OpsCenter.Firewall.CheckTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Firewall.Check
  alias OpsCenter.Firewall.NftJson
  alias OpsCenter.Firewall.NftText

  @fixture Path.expand("../../fixtures/firewall/example_render.nft", __DIR__)
  @matrix Path.expand("../../../infrastructure/firewall/flow_matrix.json", __DIR__)

  defp render, do: File.read!(@fixture)
  defp matrix, do: Check.load_matrix(@matrix)

  # Insert `rule` into the input chain right after its `type … hook input` line.
  defp with_input_rule(text, rule) do
    String.replace(
      text,
      ~r/(type filter hook input priority 0; policy drop;\n)/,
      "\\1        #{rule}\n",
      global: false
    )
  end

  describe "the example-inventory render against the declared matrix" do
    test "is compliant" do
      assert {:ok, cells} = Check.run(NftText.parse(render()), matrix(), wan: "eth0")
      assert cells > 100
    end

    test "re-opening the agent's distribution ports to every guest fails (the B-2714 shape)" do
      text =
        with_input_rule(render(), ~s(iifname "fc-bridge" tcp dport { 4369, 9200-9210 } accept))

      assert {:error, findings} = Check.run(NftText.parse(text), matrix(), wan: "eth0")

      assert Enum.any?(
               findings,
               &match?(%{zone: "guest", proto: "tcp", port: 4369, got: :accept}, &1)
             )

      assert Enum.any?(findings, &match?(%{zone: "guest", port: 9205, got: :accept}, &1))
    end

    test "opening a mesh-only log-store port to guests fails (the B-3079 shape)" do
      text =
        with_input_rule(
          render(),
          ~s(iifname "fc-bridge" ip saddr 172.20.1.0/24 tcp dport 5140 accept)
        )

      assert {:error, findings} = Check.run(NftText.parse(text), matrix(), wan: "eth0")
      assert [%{zone: z, port: 5140, expected: :drop, got: :accept} | _] = findings
      assert z in ["guest", "guest_rpc"]
    end

    test "a new undeclared public port fails, even one the matrix never mentions" do
      text = with_input_rule(render(), "iifname \"eth0\" tcp dport 8443 accept")
      assert {:error, findings} = Check.run(NftText.parse(text), matrix(), wan: "eth0")
      assert Enum.any?(findings, &match?(%{zone: "internet", port: 8443}, &1))
    end

    test "closing a declared flow fails too" do
      text = String.replace(render(), "udp dport 51820 accept", "udp dport 51821 accept")
      assert {:error, findings} = Check.run(NftText.parse(text), matrix(), wan: "eth0")

      assert Enum.any?(
               findings,
               &match?(%{zone: "internet", port: 51_820, expected: :accept}, &1)
             )
    end

    test "a default-accept input policy fails" do
      text =
        String.replace(
          render(),
          "hook input priority 0; policy drop;",
          "hook input priority 0; policy accept;"
        )

      assert {:error, findings} = Check.run(NftText.parse(text), matrix(), wan: "eth0")
      assert Enum.any?(findings, &match?(%{policy: "input", got: "accept"}, &1))
    end

    test "an expression the evaluator does not understand is a failure, not a guess" do
      text =
        with_input_rule(
          render(),
          ~s(iifname "fc-bridge" fib daddr type local tcp dport 5432 accept)
        )

      assert {:error, findings} = Check.run(NftText.parse(text), matrix(), wan: "eth0")
      assert Enum.any?(findings, &match?(%{zone: "guest", got: {:indeterminate, _}}, &1))
    end
  end

  describe "matrix scenarios (B-4963)" do
    @tag :tmp_dir
    test "a matrix can extend another and override zones, allows and probes", %{tmp_dir: dir} do
      base = %{
        "zones" => %{"internet" => %{"iifname" => "@wan", "saddr" => "198.51.100.10"}},
        "allow" => %{"internet" => ["tcp/22", "tcp/443"]},
        "probe" => ["tcp/22"]
      }

      File.write!(Path.join(dir, "base.json"), Jason.encode!(base))

      File.write!(
        Path.join(dir, "knock.json"),
        Jason.encode!(%{
          "extends" => "base.json",
          "zones" => %{"internet_admin" => %{"iifname" => "@wan", "saddr" => "203.0.113.10"}},
          "allow" => %{"internet" => ["tcp/443"], "internet_admin" => ["tcp/443"]},
          "probe" => ["tcp/7001"]
        })
      )

      m = Check.load_matrix(Path.join(dir, "knock.json"))
      assert m["zones"] |> Map.keys() |> Enum.sort() == ["internet", "internet_admin"]
      assert m["allow"]["internet"] == ["tcp/443"]
      assert Enum.sort(m["probe"]) == ["tcp/22", "tcp/7001"]
      refute Map.has_key?(m, "extends")
    end
  end

  describe "port-knocking rules (B-4963)" do
    # A knock ruleset: three knock ports feed timed sets; SSH is accepted only
    # from a source in the last set. The checker decides a first packet from a
    # source that has not knocked, so the dynamic sets are empty.
    @knock """
    table inet filter {
        set ssh_knock_1 {
            type ipv4_addr
            flags timeout
            timeout 10s
        }
        set ssh_knock_2 {
            type ipv4_addr
            flags timeout
            timeout 10s
        }
        set ssh_knocked {
            type ipv4_addr
            flags timeout
            timeout 30s
        }
        chain input {
            type filter hook input priority 0; policy drop;
            ct state established,related accept
            iifname "eth0" tcp dport 7001 add @ssh_knock_1 { ip saddr } drop
            iifname "eth0" tcp dport 7002 ip saddr @ssh_knock_1 add @ssh_knock_2 { ip saddr } drop
            iifname "eth0" tcp dport 7003 ip saddr @ssh_knock_2 update @ssh_knocked { ip saddr timeout 30s } drop
            iifname "eth0" ip saddr @ssh_knocked tcp dport 22 accept
            iifname "eth0" tcp dport 443 accept
        }
    }
    """

    @knock_matrix %{
      "zones" => %{"internet" => %{"iifname" => "@wan", "saddr" => "198.51.100.10"}},
      "allow" => %{"internet" => ["tcp/443"]},
      "probe" => ["tcp/22", "tcp/7001", "tcp/7002", "tcp/7003"]
    }

    test "set-add statements are understood: knock ports drop, SSH is closed to a source that has not knocked" do
      assert {:ok, _cells} = Check.run(NftText.parse(@knock), @knock_matrix, wan: "eth0")
    end

    test "SSH outside the knock gate is still caught" do
      text =
        String.replace(
          @knock,
          "tcp dport 443 accept",
          "tcp dport 443 accept\n        iifname \"eth0\" tcp dport 22 accept"
        )

      assert {:error, findings} = Check.run(NftText.parse(text), @knock_matrix, wan: "eth0")
      assert Enum.any?(findings, &match?(%{zone: "internet", port: 22, got: :accept}, &1))
    end
  end

  describe "live mode (nft -j list ruleset)" do
    @live %{
      "nftables" => [
        %{"metainfo" => %{"json_schema_version" => 1}},
        %{"table" => %{"family" => "inet", "name" => "filter"}},
        %{
          "chain" => %{
            "family" => "inet",
            "table" => "filter",
            "name" => "input",
            "type" => "filter",
            "hook" => "input",
            "prio" => 0,
            "policy" => "drop"
          }
        },
        %{
          "set" => %{
            "family" => "inet",
            "table" => "filter",
            "name" => "web",
            "elem" => [80, 443]
          }
        },
        %{
          "rule" => %{
            "family" => "inet",
            "table" => "filter",
            "chain" => "input",
            "expr" => [
              %{
                "match" => %{
                  "op" => "==",
                  "left" => %{"ct" => %{"key" => "state"}},
                  "right" => ["established", "related"]
                }
              },
              %{"accept" => nil}
            ]
          }
        },
        %{
          "rule" => %{
            "family" => "inet",
            "table" => "filter",
            "chain" => "input",
            "expr" => [
              %{
                "match" => %{
                  "op" => "==",
                  "left" => %{"meta" => %{"key" => "iifname"}},
                  "right" => "eth0"
                }
              },
              %{
                "match" => %{
                  "op" => "==",
                  "left" => %{"payload" => %{"protocol" => "tcp", "field" => "dport"}},
                  "right" => "@web"
                }
              },
              %{"counter" => %{"packets" => 0, "bytes" => 0}},
              %{"accept" => nil}
            ]
          }
        },
        %{
          "rule" => %{
            "family" => "inet",
            "table" => "filter",
            "chain" => "input",
            "expr" => [
              %{
                "match" => %{
                  "op" => "==",
                  "left" => %{"payload" => %{"protocol" => "ip", "field" => "saddr"}},
                  "right" => %{"prefix" => %{"addr" => "10.80.0.0", "len" => 16}}
                }
              },
              %{
                "match" => %{
                  "op" => "==",
                  "left" => %{"payload" => %{"protocol" => "tcp", "field" => "dport"}},
                  "right" => %{"set" => [22, %{"range" => [9200, 9210]}]}
                }
              },
              %{"accept" => nil}
            ]
          }
        }
      ]
    }

    @small_matrix %{
      "policy" => %{"input" => "drop"},
      "zones" => %{
        "internet" => %{"iifname" => "@wan", "saddr" => "198.51.100.10"},
        "mesh" => %{"iifname" => "wg0", "saddr" => "10.80.2.1"}
      },
      "allow" => %{
        "internet" => ["tcp/80", "tcp/443"],
        "mesh" => ["tcp/22", "tcp/9200-9210"]
      },
      "probe" => ["tcp/5432"]
    }

    test "a live ruleset that matches the matrix passes" do
      assert {:ok, _} = Check.run(NftJson.parse(@live), @small_matrix, wan: "eth0")
    end

    test "drift on the host (a hand-added accept) is reported" do
      drift = %{
        "rule" => %{
          "family" => "inet",
          "table" => "filter",
          "chain" => "input",
          "expr" => [
            %{
              "match" => %{
                "op" => "==",
                "left" => %{"payload" => %{"protocol" => "tcp", "field" => "dport"}},
                "right" => 5432
              }
            },
            %{"accept" => nil}
          ]
        }
      }

      live = update_in(@live, ["nftables"], &(&1 ++ [drift]))
      assert {:error, findings} = Check.run(NftJson.parse(live), @small_matrix, wan: "eth0")
      assert Enum.any?(findings, &match?(%{zone: "internet", port: 5432, got: :accept}, &1))
      assert Enum.any?(findings, &match?(%{zone: "mesh", port: 5432, got: :accept}, &1))
    end

    test "raw JSON text is accepted" do
      assert {:ok, _} = Check.run(NftJson.parse(Jason.encode!(@live)), @small_matrix, wan: "eth0")
    end
  end
end

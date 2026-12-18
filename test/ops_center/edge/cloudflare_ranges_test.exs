defmodule OpsCenter.Edge.CloudflareRangesTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Edge.CloudflareRanges

  @v4 ~w(173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18
         108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17
         162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22)
  @v6 ~w(2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32
         2a06:98c0::/29 2c0f:f248::/32)

  defp api(v4 \\ @v4, v6 \\ @v6),
    do: %{"success" => true, "result" => %{"ipv4_cidrs" => v4, "ipv6_cidrs" => v6, "etag" => "x"}}

  describe "from_api/1" do
    test "accepts the published shape, IPv4 then IPv6" do
      assert {:ok, list} = CloudflareRanges.from_api(api())
      assert list == @v4 ++ @v6
    end

    test "refuses a response that does not report success" do
      assert {:error, {:api_failed, _}} =
               CloudflareRanges.from_api(%{"success" => false, "errors" => [%{"code" => 1}]})

      assert {:error, :unexpected_response} = CloudflareRanges.from_api(%{"result" => %{}})
    end

    test "refuses an entry that is not a range" do
      assert {:error, {:invalid_range, "nonsense", _}} =
               CloudflareRanges.from_api(api(["nonsense" | @v4]))
    end

    test "refuses a prefix broader than any Cloudflare range could be" do
      assert {:error, {:invalid_range, "0.0.0.0/0", :prefix_too_broad_or_invalid}} =
               CloudflareRanges.from_api(api(["0.0.0.0/0" | @v4]))

      assert {:error, {:invalid_range, "10.0.0.0/7", _}} =
               CloudflareRanges.from_api(api(["10.0.0.0/7" | @v4]))

      assert {:error, {:invalid_range, "2000::/15", _}} =
               CloudflareRanges.from_api(api(@v4, ["2000::/15" | @v6]))
    end

    test "accepts the narrowest allowed prefixes" do
      assert {:ok, _} = CloudflareRanges.from_api(api(["10.0.0.0/8" | @v4], ["2000::/16" | @v6]))
    end

    test "refuses host bits and a family in the wrong list" do
      assert {:error, {:invalid_range, "173.245.48.1/20", :host_bits_set}} =
               CloudflareRanges.from_api(api(["173.245.48.1/20" | @v4]))

      assert {:error, {:invalid_range, "2400:cb00::/32", :wrong_family}} =
               CloudflareRanges.from_api(api(["2400:cb00::/32" | @v4]))
    end

    test "refuses a list too short or too long to be real" do
      assert {:error, {:too_few, :ipv4, 4}} = CloudflareRanges.from_api(api(Enum.take(@v4, 4)))
      assert {:ok, _} = CloudflareRanges.from_api(api(Enum.take(@v4, 5)))

      assert {:error, {:too_few, :ipv6, 2}} =
               CloudflareRanges.from_api(api(@v4, Enum.take(@v6, 2)))

      many = for i <- 0..90, do: "10.#{i}.0.0/16"
      assert {:error, {:too_many, 113}} = CloudflareRanges.from_api(api(@v4 ++ many))
    end
  end

  describe "decide/2" do
    test "unchanged when the networks match, whatever the order or case" do
      assert :unchanged = CloudflareRanges.decide(Enum.reverse(@v6, @v4), @v4 ++ @v6)
      assert :unchanged = CloudflareRanges.decide(["2400:CB00::/32" | tl(@v6)], @v6)
    end

    test "applies additions of any size" do
      new = ~w(198.51.100.0/24 203.0.113.0/24)

      assert {:apply, %{added: ^new, removed: []}} =
               CloudflareRanges.decide(@v4 ++ @v6, @v4 ++ @v6 ++ new)
    end

    test "applies removals up to max(2, 25%) and refuses one more" do
      current = @v4 ++ @v6
      # 22 ranges in force: 25% is 5.
      assert CloudflareRanges.removal_allowance(22) == 5

      assert {:apply, %{removed: removed}} =
               CloudflareRanges.decide(current, Enum.drop(current, 5))

      assert length(removed) == 5

      assert {:refuse, {:too_many_removed, removed, 5}} =
               CloudflareRanges.decide(current, Enum.drop(current, 6))

      assert length(removed) == 6
    end

    test "a short list still may lose two" do
      assert CloudflareRanges.removal_allowance(3) == 2
      assert {:apply, _} = CloudflareRanges.decide(Enum.take(@v4, 3), Enum.take(@v4, 1))
      assert {:refuse, _} = CloudflareRanges.decide(Enum.take(@v4, 4), [])
    end

    test "an empty host (a missing file) takes the whole list" do
      assert {:apply, %{added: added, removed: []}} = CloudflareRanges.decide([], @v4)
      assert added == @v4
    end
  end

  describe "host output parsing" do
    @show_acl """
    # id (file) description
    0 (/etc/haproxy/cloudflare-ips.lst) pattern loaded from file '/etc/haproxy/cloudflare-ips.lst' used by acl at file '/etc/haproxy/haproxy.cfg' line 54. curr_ver=0 next_ver=0 entry_cnt=22
    1 () acl 'src' file '/etc/haproxy/haproxy.cfg' line 54. curr_ver=0 next_ver=0 entry_cnt=0

    """

    test "loaded_path finds the list by basename, or says the host is not in scope" do
      assert CloudflareRanges.loaded_path(@show_acl) == "/etc/haproxy/cloudflare-ips.lst"

      assert CloudflareRanges.loaded_path("# id (file) description\n1 () acl 'src' file 'x' line 1.\n") ==
               nil
    end

    test "loaded_path picks the Cloudflare list among other loaded files" do
      out = """
      # id (file) description
      0 (/etc/haproxy/domains.map) pattern loaded from file '/etc/haproxy/domains.map'. entry_cnt=3
      1 (/etc/haproxy/cloudflare-ips.lst) pattern loaded from file '/etc/haproxy/cloudflare-ips.lst'. entry_cnt=22
      """

      assert CloudflareRanges.loaded_path(out) == "/etc/haproxy/cloudflare-ips.lst"

      only_other =
        "# id (file) description\n0 (/etc/haproxy/domains.map) pattern loaded from file. entry_cnt=3\n"

      assert CloudflareRanges.loaded_path(only_other) == nil
    end

    test "parse_show_acl_entries reads `0x<ref> <value>` lines" do
      out = "0x55e8d726f5a0 173.245.48.0/20\n0x55e8d7270cd0 2400:cb00::/32\n\n"

      assert {:ok, ["173.245.48.0/20", "2400:cb00::/32"]} =
               CloudflareRanges.parse_show_acl_entries(out)

      assert {:error, {:unexpected_acl_line, _}} =
               CloudflareRanges.parse_show_acl_entries("Unknown ACL.\n")
    end

    test "parse_list_file skips blanks and comments and refuses anything else" do
      assert {:ok, ["173.245.48.0/20"]} =
               CloudflareRanges.parse_list_file("# seed\n\n173.245.48.0/20\n")

      assert {:error, {:invalid_range, "garbage", _}} =
               CloudflareRanges.parse_list_file("173.245.48.0/20\ngarbage\n")
    end

    test "render writes one range per line" do
      assert CloudflareRanges.render(["a/1", "b/2"]) == "a/1\nb/2\n"
    end
  end
end

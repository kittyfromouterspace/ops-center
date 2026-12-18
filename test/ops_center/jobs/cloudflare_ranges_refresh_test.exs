defmodule OpsCenter.Jobs.CloudflareRangesRefreshTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.CloudflareRangesRefresh, as: Job
  alias OpsCenter.Monitoring.Rules.CloudflareRangesRefresh, as: Rule

  @path "/etc/haproxy/cloudflare-ips.lst"
  @old ~w(173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 2400:cb00::/32)
  @new @old ++ ~w(198.51.100.0/24)

  # A fake host: an HAProxy runtime socket and a filesystem, answering as
  # HAProxy 3.2 does (success = empty reply, failure = a message).
  defp host(opts) do
    state = %{
      loaded?: Keyword.get(opts, :loaded?, true),
      live: Keyword.get(opts, :live, @old),
      file: Keyword.get(opts, :file, Enum.map_join(@old, "", &(&1 <> "\n"))),
      reject: Keyword.get(opts, :reject, []),
      write: Keyword.get(opts, :write, :ok),
      commit: Keyword.get(opts, :commit, :apply),
      versions: %{},
      next: 1,
      log: []
    }

    {:ok, pid} = Agent.start_link(fn -> state end)

    rpc = fn _node, module, fun, args ->
      Agent.get_and_update(pid, fn s ->
        s = %{s | log: s.log ++ [{module, fun, args}]}
        handle(s, module, fun, args)
      end)
    end

    {pid, rpc}
  end

  defp handle(s, Fusebox.FS, :read_file, [@path]) do
    reply = if s.file == :enoent, do: {:error, :enoent}, else: {:ok, s.file}
    {reply, s}
  end

  defp handle(s, Fusebox.FS, :write_file, [@path, content]) do
    case s.write do
      :ok -> {:ok, %{s | file: content}}
      error -> {error, s}
    end
  end

  defp handle(s, Fusebox.HAProxyRuntime, :exec, [cmd]), do: exec(s, String.split(cmd, " "))

  defp exec(s, ["show", "acl"]) do
    line =
      if s.loaded?,
        do: "0 (#{@path}) pattern loaded from file '#{@path}' used by acl. entry_cnt=0\n",
        else: ""

    {{:ok, "# id (file) description\n" <> line <> "1 () acl 'src' file 'x' line 1.\n\n"}, s}
  end

  defp exec(s, ["show", "acl", @path]) do
    {{:ok, Enum.map_join(s.live, "", &"0x5500 #{&1}\n") <> "\n"}, s}
  end

  defp exec(s, ["prepare", "acl", @path]) do
    v = s.next

    {{:ok, "New version created: #{v}\n\n"}, %{s | next: v + 1, versions: Map.put(s.versions, v, [])}}
  end

  defp exec(s, ["add", "acl", "@" <> v, @path, cidr]) do
    if cidr in s.reject do
      {{:ok, "'#{cidr}' is not a valid IPv4 or IPv6 address.\n\n"}, s}
    else
      v = String.to_integer(v)
      {{:ok, "\n"}, %{s | versions: Map.update!(s.versions, v, &(&1 ++ [cidr]))}}
    end
  end

  # `commit: :noop` answers like a success but leaves the live list alone.
  defp exec(%{commit: :noop} = s, ["commit", "acl", "@" <> _v, @path]), do: {{:ok, "\n"}, s}

  defp exec(s, ["commit", "acl", "@" <> v, @path]) do
    {{:ok, "\n"}, %{s | live: Map.fetch!(s.versions, String.to_integer(v))}}
  end

  defp state(pid), do: Agent.get(pid, & &1)

  defp commits(pid) do
    pid |> state() |> Map.get(:log) |> Enum.count(&match?({_, :exec, ["commit" <> _]}, &1))
  end

  describe "refresh_host/3" do
    test "a new published range reaches the file and the live list" do
      {pid, rpc} = host([])

      assert {:applied, @path, %{added: ["198.51.100.0/24"], removed: [], file_only?: false}} =
               Job.refresh_host(:n, @new, rpc)

      s = state(pid)
      assert s.live == @new
      assert s.file == Enum.map_join(@new, "", &(&1 <> "\n"))
    end

    test "the live list is swapped before the file is written" do
      {pid, rpc} = host([])
      Job.refresh_host(:n, @new, rpc)

      steps =
        pid
        |> state()
        |> Map.get(:log)
        |> Enum.map(fn
          {Fusebox.FS, :write_file, _} -> :write
          {_, :exec, ["commit" <> _]} -> :commit
          _ -> nil
        end)
        |> Enum.reject(&is_nil/1)

      assert steps == [:commit, :write]
    end

    test "a host already current is left alone" do
      {pid, rpc} = host([])
      assert {:current, @path} = Job.refresh_host(:n, @old, rpc)
      assert commits(pid) == 0
      refute Enum.any?(state(pid).log, &match?({Fusebox.FS, :write_file, _}, &1))
    end

    test "a host whose HAProxy does not load the list is not touched" do
      {pid, rpc} = host(loaded?: false)
      assert :not_in_scope = Job.refresh_host(:n, @new, rpc)
      assert length(state(pid).log) == 1
    end

    test "a stale file under a current live list is rewritten without a swap" do
      {pid, rpc} = host(file: "173.245.48.0/20\n")

      assert {:applied, @path, %{file_only?: true}} = Job.refresh_host(:n, @old, rpc)
      assert commits(pid) == 0
      assert state(pid).file == Enum.map_join(@old, "", &(&1 <> "\n"))
    end

    test "a missing file is written" do
      {pid, rpc} = host(file: :enoent)
      assert {:applied, @path, _} = Job.refresh_host(:n, @old, rpc)
      assert state(pid).file != :enoent
    end

    test "an entry HAProxy rejects reaches neither the live list nor the file" do
      {pid, rpc} = host(reject: ["198.51.100.0/24"])

      assert {:failed, :add, {"198.51.100.0/24", _}} = Job.refresh_host(:n, @new, rpc)
      assert commits(pid) == 0
      assert state(pid).live == @old
      # A bad entry in the file would fail the next `haproxy -c` and freeze the
      # assembler (B-068). Found against a real HAProxy 3.2.
      assert state(pid).file == Enum.map_join(@old, "", &(&1 <> "\n"))
    end

    test "a failed file write after a good swap is reported, with the new list live" do
      {pid, rpc} = host(write: {:error, :eacces})

      assert {:failed, :write_file, {:error, :eacces}} = Job.refresh_host(:n, @new, rpc)
      assert state(pid).live == @new
      assert state(pid).file == Enum.map_join(@old, "", &(&1 <> "\n"))
    end

    test "a commit that did not take is caught by the read-back" do
      {_pid, rpc} = host(commit: :noop)
      assert {:failed, :verify, %{live: @old}} = Job.refresh_host(:n, @new, rpc)
    end

    test "too many removals are refused without touching the host" do
      {pid, rpc} = host(live: @new)

      assert {:refused, @path, {:too_many_removed, removed, 2}} =
               Job.refresh_host(:n, Enum.take(@new, 2), rpc)

      assert length(removed) == 3
      assert commits(pid) == 0
      refute Enum.any?(state(pid).log, &match?({Fusebox.FS, :write_file, _}, &1))
    end

    test "a host with no runtime socket file runs no serving HAProxy: not in scope" do
      rpc = fn _node, Fusebox.HAProxyRuntime, :exec, ["show acl"] ->
        {:error, {:socket_connect_failed, :enoent}}
      end

      assert :not_in_scope = Job.refresh_host(:n, @new, rpc)
    end

    test "a refused socket connection is still a failure" do
      rpc = fn _node, Fusebox.HAProxyRuntime, :exec, ["show acl"] ->
        {:error, {:socket_connect_failed, :econnrefused}}
      end

      assert {:failed, {:runtime, "show acl"}, _} = Job.refresh_host(:n, @new, rpc)
    end

    test "an unreachable runtime socket is a failure, not 'not in scope'" do
      rpc = fn _node, _m, _f, _a -> {:badrpc, :nodedown} end

      assert {:failed, {:runtime, "show acl"}, {:badrpc, :nodedown}} =
               Job.refresh_host(:n, @new, rpc)
    end
  end

  describe "refresh_fleet/3 findings" do
    test "an applied change notifies at info, a current host is silent" do
      {_, changed} = host([])
      {_, current} = host(live: @new, file: Enum.map_join(@new, "", &(&1 <> "\n")))

      rpc = fn node, m, f, a ->
        if node == :s4, do: changed.(node, m, f, a), else: current.(node, m, f, a)
      end

      assert [%{rule_module: Rule, scope_key: "cloudflare_ranges/server4", severity: :info} = f] =
               Job.refresh_fleet([{:s4, "server4"}, {:s5, "server5"}], @new, rpc)

      assert f.message =~ "added 198.51.100.0/24"
    end

    test "a refusal and a failure notify at warning" do
      assert [%{severity: :warning, metadata: %{"outcome" => "refused"}}] =
               Job.host_findings("server4", {:refused, @path, {:too_many_removed, ["a/1"], 2}})

      assert [%{severity: :warning, metadata: %{"outcome" => "failed"}}] =
               Job.host_findings("server4", {:failed, :commit, "boom"})
    end

    test "connected hosts with none in scope raise a coverage warning" do
      {_, rpc} = host(loaded?: false)

      assert [%{scope_key: "cloudflare_ranges/coverage", severity: :warning}] =
               Job.refresh_fleet([{:s6, "server6"}], @new, rpc)

      assert [] = Job.refresh_fleet([], @new, rpc)
    end
  end

  test "the rule is event-sourced and kept out of the registry" do
    assert Rule.evaluate() == []
    assert Rule.event_ttl_ms() > to_timeout(hour: 6)
    refute Rule in OpsCenter.Monitoring.Registry.rules()
  end
end

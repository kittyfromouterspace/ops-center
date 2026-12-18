defmodule OpsCenter.DnsBootstrap do
  @moduledoc """
  B-1434: make sure the BEAM can actually resolve hostnames.

  ## The failure

  Erlang reads `/etc/resolv.conf` ONCE, during `inet_config` at VM start, and
  caches the result in `inet_db` for the life of the node. In a Firecracker
  guest the network is configured by `/sbin/init` at boot, so if the BEAM wins
  that race it comes up with:

      :inet_db.res_option(:nameserver)  #=> []

  and every outbound lookup fails with `:nxdomain` — permanently, for that VM's
  whole lifetime, no matter that `nslookup` from a shell in the same guest
  works perfectly. Nothing retries, because from Erlang's point of view the
  configuration is simply empty rather than broken.

  ## How it presented

  Intermittently and per-VM, which is the worst shape for a bug to have. On
  2026-09-08 `ops_center@10.10.1.169` could not reach api.osv.dev
  (`%Req.TransportError{reason: :nxdomain}`) while `@10.10.1.214` refreshed
  advisories from it fifteen minutes later. It looked like an OSV outage, then
  like an egress rule. It was neither: one VM had lost the race and the other
  had not. The same node then blocked B-1434 entirely by failing to fetch
  Canonical's OVAL feed.

  Because whichever node runs a given Oban job is a coin flip (B-831), the
  visible effect was a scanner that silently degraded to cached data on some
  runs and not others.

  ## The fix

  Re-read `/etc/resolv.conf` at application start — by which point init has
  long finished — and install the nameservers explicitly. Also set the lookup
  order to `[:dns, :file]` so resolution goes through Erlang's own resolver
  rather than the native port program, which fails the same way and gives no
  better diagnostics.

  Idempotent and non-fatal: a node that already has nameservers is left alone,
  and a host with no readable resolv.conf logs and carries on rather than
  taking the application down over it.
  """

  require Logger

  @resolv_conf "/etc/resolv.conf"

  @doc """
  Install nameservers from resolv.conf if the BEAM has none.

  Returns `:ok` always — DNS bootstrapping must never be the reason the
  application fails to boot.
  """
  @spec configure() :: :ok
  def configure(path \\ @resolv_conf) do
    case :inet_db.res_option(:nameserver) do
      [] ->
        install_from(path)

      existing ->
        Logger.debug("DnsBootstrap: #{length(existing)} nameserver(s) already configured")
    end

    :ok
  rescue
    e ->
      Logger.warning("DnsBootstrap: skipped (#{Exception.message(e)})")
      :ok
  end

  # sobelow_skip ["Traversal.FileModule"]
  #
  # `path` defaults to the @resolv_conf module attribute and is only ever
  # overridden by tests. It is not reachable from user input, and the file is
  # read, never written. Flagged Low Confidence purely because the argument is
  # a variable rather than a literal.
  defp install_from(path) do
    case File.read(path) do
      {:ok, contents} ->
        servers = parse_nameservers(contents)
        Enum.each(servers, &:inet_db.add_ns/1)

        if servers == [] do
          # B-1438: do NOT switch the lookup order here. Erlang's own resolver
          # with an empty nameserver list fails EVERY lookup, and switching away
          # from `:native` throws away the last path that might still work. A
          # failed bootstrap must leave the node no worse than it found it.
          Logger.warning(
            "DnsBootstrap: #{path} contained no usable nameserver — leaving the lookup order " <>
              "alone so :native stays available (B-1438)"
          )
        else
          # Prefer Erlang's own resolver. `:native` goes through the inet_gethost
          # port program, which fails identically in this situation and reports
          # only :nxdomain, so it hides the problem rather than working around it.
          :inet_db.set_lookup([:dns, :file])

          Logger.info(
            "DnsBootstrap: installed #{length(servers)} nameserver(s) from #{path} " <>
              "(the BEAM had none — it started before the guest network was configured)"
          )
        end

      {:error, reason} ->
        # :eacces is the case actually seen in production. /etc/resolv.conf is
        # written by the guest init with `echo >`, which preserves the mode of
        # whatever the base image shipped — 0700 in the ops_center and
        # third_app images — and the app is dropped to a non-root
        # user (B-367), so it cannot read its own resolver config.
        #
        # init.j2 now chmods it 644, but that only takes effect for VMs built
        # from a rebuilt base image. Falling back to the default gateway keeps
        # DNS working in the meantime, and is principled rather than a guess:
        # in this fleet the fc-bridge gateway IS the guest's resolver
        # (OpsCenter.Topology, 172.20.N.1).
        Logger.warning(
          "DnsBootstrap: could not read #{path} (#{inspect(reason)}) — " <>
            "falling back to the default gateway as resolver"
        )

        fallback_to_gateway()
    end
  end

  defp fallback_to_gateway do
    case default_gateway() do
      {:ok, ip} ->
        install_gateway_resolver(ip)

      :error ->
        Logger.warning("DnsBootstrap: no default gateway found — outbound lookups will fail")
    end
  end

  # B-1438: `add_ns/1` on its own DOES NOT SURVIVE, and the way it fails is
  # invisible.
  #
  # Erlang keeps re-reading the file named by inet_db's `resolv_conf` option,
  # and each failed read REPLACES the nameserver list rather than leaving it
  # be. So pointing it at the unreadable /etc/resolv.conf silently undid this
  # fallback seconds after it was installed, while the "using default gateway"
  # log line above still claimed success — the half that persisted (`lookup`)
  # was the half you could see. Observed on ops_center 2026-09-08: the control
  # plane ran for hours with `lookup=[:dns, :file]` and `nameserver=[]`, which
  # is a guaranteed permanent :nxdomain, and took the whole dependency scanner
  # down with it while reporting a clean fleet.
  #
  # The cure is to stop handing Erlang a file it cannot read: write one the app
  # CAN read and make that the watched file, so every future re-read reinstalls
  # the gateway instead of clearing it. That is deliberately robust to being
  # wrong about exactly WHEN Erlang re-reads — it makes the re-read correct
  # rather than trying to avoid it.
  defp install_gateway_resolver(ip) do
    case write_fallback_resolv_conf(ip, fallback_path()) do
      {:ok, path} ->
        # set_resolv_conf/1 both loads the file and makes it the watched one.
        :inet_db.set_resolv_conf(String.to_charlist(path))

      {:error, reason} ->
        Logger.warning(
          "DnsBootstrap: could not write a readable resolv.conf (#{inspect(reason)}) — " <>
            "installing the gateway directly, which may not survive an inet_db re-read (B-1438)"
        )

        :inet_db.add_ns(ip)
    end

    confirm_resolver(ip)
  end

  # B-1438: check the POST-CONDITION instead of trusting that the calls above
  # did what they said. Asserting only that a log line was emitted is precisely
  # what let the original bug ship.
  defp confirm_resolver(ip) do
    case :inet_db.res_option(:nameserver) do
      [] ->
        Logger.error(
          "DnsBootstrap: gateway #{:inet.ntoa(ip)} did NOT take — the nameserver list is still " <>
            "empty. Leaving the lookup order alone so :native stays available; outbound DNS from " <>
            "this node is broken and needs an operator (B-1438)"
        )

      servers ->
        :inet_db.set_lookup([:dns, :file])

        Logger.info(
          "DnsBootstrap: using default gateway #{:inet.ntoa(ip)} as nameserver " <>
            "(#{length(servers)} installed, watching #{inspect(:inet_db.res_option(:resolv_conf))})"
        )
    end
  end

  @doc """
  B-1438: where the self-written fallback resolv.conf lives.

  It only has to outlive the VM, and it must be readable by the non-root user
  the app is dropped to (B-367) — which is the whole reason the guest's own
  /etc/resolv.conf is unusable here.
  """
  @spec fallback_path() :: Path.t()
  def fallback_path, do: Path.join(System.tmp_dir() || "/tmp", "ops_center_resolv.conf")

  @doc """
  The contents written to `fallback_path/0` for a gateway address.

  Pure and public so the round trip that actually matters is testable: what we
  hand Erlang must parse back to the nameserver we intended. A file that Erlang
  reads successfully but derives NO nameserver from would clear the list just as
  effectively as an unreadable one.
  """
  @spec fallback_contents(:inet.ip_address()) :: String.t()
  def fallback_contents(ip), do: "nameserver #{:inet.ntoa(ip)}\n"

  @doc """
  Write the fallback resolv.conf, world-readable. Returns `{:ok, path}`.

  Public for tests; callers pass an explicit path so nothing in the suite has to
  touch the real one.
  """
  # sobelow_skip ["Traversal.FileModule"]
  #
  # `path` comes from `fallback_path/0` (a module-derived tmp path) or from a
  # test. It is never reachable from user input.
  @spec write_fallback_resolv_conf(:inet.ip_address(), Path.t()) ::
          {:ok, Path.t()} | {:error, term()}
  def write_fallback_resolv_conf(ip, path) do
    with :ok <- File.write(path, fallback_contents(ip)),
         :ok <- File.chmod(path, 0o644) do
      {:ok, path}
    end
  end

  # /proc/net/route is world-readable. Columns: Iface Destination Gateway ...
  # with a Destination of 00000000 marking the default route and Gateway a
  # little-endian hex IPv4.
  defp default_gateway do
    case File.read("/proc/net/route") do
      {:ok, contents} -> parse_default_gateway(contents)
      _ -> :error
    end
  end

  @doc """
  Default-route gateway from /proc/net/route contents.

  Public and pure because the address is stored LITTLE-ENDIAN hex, which is
  exactly the kind of detail that is easy to get subtly backwards and hard to
  notice — a reversed address is a valid-looking IP that simply never answers.
  """
  @spec parse_default_gateway(String.t()) :: {:ok, :inet.ip4_address()} | :error
  def parse_default_gateway(contents) when is_binary(contents) do
    case String.split(contents, "\n", trim: true) do
      [_header | rows] ->
        rows
        |> Enum.map(&String.split(&1, ~r/\s+/, trim: true))
        |> Enum.find_value(:error, fn
          [_iface, "00000000", gw | _rest] -> parse_le_hex_ip(gw)
          _ -> nil
        end)

      _ ->
        :error
    end
  end

  defp parse_le_hex_ip(hex) when byte_size(hex) == 8 do
    case Integer.parse(hex, 16) do
      {0, _} ->
        nil

      {n, _} ->
        <<a, b, c, d>> = <<n::32>>
        {:ok, {d, c, b, a}}

      :error ->
        nil
    end
  end

  defp parse_le_hex_ip(_), do: nil

  @doc """
  Nameserver addresses from resolv.conf text.

  Pure and public so the parsing is testable without touching /etc. Anything
  that is not a parseable IPv4/IPv6 literal is dropped — a malformed entry
  installed as a nameserver would silently break resolution rather than
  improve it.
  """
  @spec parse_nameservers(String.t()) :: [:inet.ip_address()]
  def parse_nameservers(contents) when is_binary(contents) do
    contents
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> Enum.flat_map(fn line ->
      case String.split(line, ~r/\s+/, trim: true) do
        ["nameserver", addr | _] -> parse_addr(addr)
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp parse_addr(addr) do
    # Strip any zone index ("fe80::1%eth0"), which :inet cannot parse.
    addr = addr |> String.split("%") |> hd()

    case :inet.parse_address(String.to_charlist(addr)) do
      {:ok, ip} -> [ip]
      {:error, _} -> []
    end
  end
end

defmodule OpsCenter.Insight.EdgeSignals do
  @moduledoc """
  B-2746: the public edge into the security pipeline — HAProxy HTTP logs →
  `:security` signals for scan patterns and 5xx bursts.

  The gap: Falco and sshd evidence reaches the SOC, but the edge — where the
  internet actually knocks — does not. One IP walking 404s across tenants is
  invisible today.

  Two signals (both `kind: :security`, facts.standalone — they ARE
  situations on their own):

    * `edge_scan` — one source IP with ≥ `@scan_min_4xx` 4xx in the window
      AND ≥ `@scan_min_domains` distinct backends (a crawler walking the
      fleet), or ≥ `@single_min_4xx` 4xx on one backend. Entities:
      `source_ip:<ip>` (the cross-source rule's anchor) + `project:<slug>`
      per backend probed.
    * `edge_5xx_burst` — ≥ `@burst_min_5xx` 5xx on one backend in the window.
      Could also be our own outage — a SIGNAL, not an alert; the correlator
      decides what it belongs with.

  B-2835: RFC1918 source IPs (the fc-bridge VM subnets) are NOT edge actors —
  a 4xx burst from one is our own fleet hairpinning through a tier or a
  misdirected probe, i.e. MISCONFIGURATION EVIDENCE, not a scan. Those raise
  the quiet `edge_internal_traffic` signal (severity info, standalone false —
  it correlates, it does not page) and never enter the `edge_scan` class.

  Volume discipline: 1 h cooldown per (signal, ip-or-backend), 20/day cap.
  The 10-min window is deduped on the log pipeline's double-ship first
  (B-2181). Best-effort throughout.
  """

  alias OpsCenter.Edge.CloudflareRanges
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.VictoriaLogs.Client, as: VictoriaLogsClient

  require Ash.Query
  require Logger

  @window_min 10
  @scan_min_4xx 20
  @scan_min_domains 2
  @single_min_4xx 40
  @burst_min_5xx 20
  # B-3226: exploitation evidence the scorer reads as a fact — 1.0 means the
  # source IP got a 2xx/5xx out of a sensitive path (the probe LANDED), 0.0
  # means the window held nothing but 404/403 probes (a crawler, not an
  # intrusion). 0.0 is deliberate, not 0.1: once the scan carries its project
  # entities (this ticket), blast_radius + importance alone put a lone scan at
  # 33 raw — any positive evidence rounds 17.4 up to 18 (P3). 0.0 is what
  # holds the P4 acceptance bar (17) for a pure spray.
  @exploit_evidence 1.0
  @probe_evidence 0.0
  @sensitive_path ~r{/admin|/wp-(admin|login)|/xmlrpc|/phpmyadmin|/\.env|/\.git|/\.aws|/\.ssh|/login|/signin|/auth|/setup|/config|\.(sql|bak|dump)$}
  @cooldown_s 3600
  @default_daily_cap 20

  # haproxy HTTP log lines are parsed by OpsCenter.Traffic.LogLine (B-3235),
  # which already carries the five request captures — including the sanitised
  # CF-Connecting-IP — in a `{…}` block before the quoted request. B-3225 keys
  # the scan on that client address rather than the Cloudflare TCP peer.

  @doc "One scan. Returns the number of signals emitted."
  @spec scan(DateTime.t()) :: non_neg_integer()
  def scan(now \\ DateTime.utc_now()) do
    {:ok, entries, _errors} =
      victoria_logs().query_cluster("app_name:haproxy", start: "#{@window_min}m", limit: 10_000)

    ranges = cloudflare_ranges()

    lines =
      entries
      |> Enum.uniq_by(&{&1["_time"], &1["_msg"]})
      |> Enum.flat_map(&parse_line(&1, ranges))

    count_scans(lines, now) + count_5xx_bursts(lines, now)
  end

  @doc false
  def parse_line(entry), do: parse_line(entry, cloudflare_ranges())

  @doc false
  def parse_line(entry, cf_ranges) do
    msg = entry["_msg"] || ""

    case OpsCenter.Traffic.LogLine.parse(msg) do
      {:ok, line} when is_binary(line.method) and is_binary(line.path) ->
        {client, via_cloudflare?, unknown_client?} = client_for(line, cf_ranges)

        [
          %{
            ip: client,
            peer_ip: line.peer_ip,
            via_cloudflare: via_cloudflare?,
            unknown_client: unknown_client?,
            backend: line.backend,
            routed: routed?(line),
            status: line.status,
            method: line.method,
            path: line.path
          }
        ]

      _ ->
        []
    end
  end

  # A request HAProxy matched to no backend is logged against its own frontend
  # (`ft_https~ ft_https/<NOSRV> … 503`): a Host header that no project serves
  # — the bare server IPs, an unconfigured `www.` name, a domain whose DNS still
  # points here. HAProxy answers those itself, so their 503s say nothing about
  # an app. A real backend with every server down stays routed
  # (`be_blog/<NOSRV> 503`) and still counts as a 5xx burst.
  defp routed?(%{frontend: frontend, backend: backend}), do: backend != String.trim_trailing(frontend, "~")

  # The capture block is the trustworthy source: HAProxy deletes CF-Connecting-IP
  # unless the peer is a Cloudflare edge (B-2176), so a present header IS the
  # client and an empty one on a captured line means a direct connection. An old
  # line without captures cannot attribute a CF peer at all — label it unknown
  # so the scan never emits `source_ip:<cloudflare range>` (B-3225).
  defp client_for(%{captured?: true, cf_client_ip: client}, _ranges) when is_binary(client) and client != "",
    do: {client, true, false}

  defp client_for(%{captured?: true} = line, _ranges), do: {line.client_ip || line.peer_ip, false, false}

  defp client_for(line, cf_ranges), do: {line.peer_ip, false, CloudflareRanges.contains?(cf_ranges, line.peer_ip)}

  # The CF ranges are read from the same fixed list HAProxy enforces (a literal
  # path, never caller input). Tests inject a list with :cloudflare_ranges; a
  # missing/unreadable file means we cannot recognise a CF peer, which is why
  # the captured header itself remains authoritative.
  @cf_ranges_path "/etc/haproxy/cloudflare-ips.lst"

  defp cloudflare_ranges do
    case Application.get_env(:ops_center, :cloudflare_ranges) do
      ranges when is_list(ranges) ->
        ranges

      _ ->
        case File.read(@cf_ranges_path) do
          {:ok, content} ->
            case CloudflareRanges.parse_list_file(content) do
              {:ok, ranges} -> ranges
              {:error, _} -> []
            end

          _ ->
            []
        end
    end
  end

  defp backend_slug(backend) do
    case backend do
      "be_" <> slug -> slug
      _ -> nil
    end
  end

  # --- scan patterns ----------------------------------------------------------

  # B-3226: the scan itself is still the 4xx spray, but the classification the
  # scorer consumes is computed over ALL of the IP's lines — a 2xx/5xx on a
  # sensitive path is probing that landed, a 404/403-only spray is a crawler.
  defp count_scans(lines, now) do
    lines
    |> Enum.group_by(& &1.ip)
    |> Enum.reduce(0, fn {ip, ip_lines}, n ->
      hits = Enum.filter(ip_lines, &(&1.status >= 400 and &1.status < 500))
      {sensitive_hits, evidence} = sensitive_evidence(ip_lines)

      domains = hits |> Enum.map(&backend_slug(&1.backend)) |> Enum.uniq() |> length()
      total = length(hits)
      {worst_status, worst_hits} = worst_status(hits)

      scan? =
        (total >= @scan_min_4xx and domains >= @scan_min_domains) or total >= @single_min_4xx

      # B-3225: a Cloudflare peer with no (sanitised) header gives us no client
      # address. Never name the edge itself as `source_ip` — that would blame
      # Cloudflare and, if anything ever auto-banned from this signal, cut off
      # every site behind it. The peer is kept only as evidence.
      unknown_client? = Enum.any?(hits, & &1.unknown_client)
      via_cloudflare? = Enum.any?(hits, & &1.via_cloudflare)

      source_entity =
        if unknown_client?, do: "edge:via_cloudflare_unknown_client", else: "source_ip:#{ip}"

      source_fact =
        if unknown_client?,
          do: %{"source_label" => "via_cloudflare_unknown_client", "peer_ip" => ip},
          else: %{"source_ip" => ip}

      cooldown_key = if unknown_client?, do: "edge_scan_unknown:#{ip}", else: ip

      cond do
        # B-2835: an internal source crossing the scan thresholds is our own
        # fleet misbehaving (VM hairpinning, misdirected probe) — raise the
        # quiet misconfigured-traffic signal instead of edge_scan. Own 1h
        # cooldown; deliberately NOT gated on the daily cap (info severity,
        # ≤1/IP/hour by cooldown, must not be starved by a full scan budget).
        scan? and private_ip?(ip) and fresh?("edge_internal", ip, now) ->
          projects =
            hits |> Enum.map(&backend_slug(&1.backend)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

          Signals.emit(%{
            kind: :security,
            source_ref: "security:edge_internal:#{ip}:#{DateTime.to_unix(DateTime.truncate(now, :second))}",
            entities: ["source_ip:#{ip}", "edge:internal" | Enum.map(projects, &"project:#{&1}")],
            facts: %{
              "source" => "edge",
              "rule" => "edge_internal_traffic",
              "severity" => "info",
              "message" =>
                "#{total} 4xx from INTERNAL #{ip} across #{domains} backend(s) in #{@window_min}m (worst: #{worst_status} x #{length(worst_hits)}) — fleet VM hairpinning or misdirected probe; identify the VM and repoint it",
              "source_ip" => ip,
              "standalone" => false,
              "window_count" => total,
              "domains" => domains
            },
            observed_at: DateTime.truncate(now, :second)
          })

          n + 1

        scan? and private_ip?(ip) ->
          Logger.info("EdgeSignals: internal-source burst from #{ip} held (cooldown)")
          n

        scan? and fresh?("edge_scan", cooldown_key, now) and cap_ok?(now) ->
          projects =
            hits |> Enum.map(&backend_slug(&1.backend)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

          peer_facts =
            if via_cloudflare?,
              do: %{
                "via_cloudflare" => true,
                "peer_ip" => hits |> Enum.map(& &1.peer_ip) |> Enum.uniq() |> Enum.join(", ")
              },
              else: %{}

          Signals.emit(%{
            kind: :security,
            source_ref:
              "security:#{if(unknown_client?, do: "edge_unknown", else: "edge_scan")}:#{cooldown_key}:#{DateTime.to_unix(DateTime.truncate(now, :second))}",
            entities: [source_entity, "edge:scan" | Enum.map(projects, &"project:#{&1}")],
            facts:
              %{
                "source" => "edge",
                "rule" => "edge_scan",
                "severity" => "warning",
                "message" =>
                  "#{total} 4xx from #{ip} across #{domains} backend(s) in #{@window_min}m (worst: #{worst_status} x #{length(worst_hits)})",
                "standalone" => true,
                "window_count" => total,
                "domains" => domains,
                "sensitive_hits" => sensitive_hits,
                "exploitation_evidence" => evidence
              }
              |> Map.merge(source_fact)
              |> Map.merge(peer_facts),
            observed_at: DateTime.truncate(now, :second)
          })

          n + 1

        scan? ->
          Logger.warning("EdgeSignals: edge_scan for #{ip} held (cooldown or daily cap)")
          n

        true ->
          n
      end
    end)
  end

  # --- 5xx bursts ---------------------------------------------------------------

  defp count_5xx_bursts(lines, now) do
    lines
    |> Enum.filter(&(&1.status >= 500 and &1.routed))
    |> Enum.group_by(& &1.backend)
    |> Enum.reduce(0, fn {backend, hits}, n ->
      count = length(hits)

      if count >= @burst_min_5xx and fresh?("edge_5xx_burst", backend, now) and cap_ok?(now) do
        project = backend_slug(backend)
        sample = Enum.max_by(hits, & &1.status)

        Signals.emit(%{
          kind: :security,
          source_ref: "security:edge5xx:#{backend}:#{DateTime.to_unix(DateTime.truncate(now, :second))}",
          entities:
            ["edge:5xx_burst", "backend:#{backend}"] ++
              if(project, do: ["project:#{project}"], else: []),
          facts: %{
            "source" => "edge",
            "rule" => "edge_5xx_burst",
            "severity" => "warning",
            "message" => "#{count} 5xx on #{backend} in #{@window_min}m (worst: #{sample.status})",
            "backend" => backend,
            "standalone" => true,
            "window_count" => count
          },
          observed_at: DateTime.truncate(now, :second)
        })

        n + 1
      else
        n
      end
    end)
  end

  # B-2835: RFC1918 — the fc-bridge VM subnets and any internal net. Our VMs
  # reaching the edge are fleet traffic, never internet actors.
  defp private_ip?("10." <> _), do: true
  defp private_ip?("192.168." <> _), do: true

  defp private_ip?("172." <> rest) do
    case Integer.parse(rest) do
      {octet, "." <> _} when octet in 16..31 -> true
      _ -> false
    end
  end

  defp private_ip?(_), do: false

  # total-safe: an IP whose lines hold no 4xx (e.g. a 5xx-only client) is never
  # a scan candidate — `scan?` is false, and the value only renders in scan
  # messages, so the placeholder never surfaces. Keeps all-lines grouping from
  # crashing on Enum.max_by([]) (B-3226 follow-up).
  defp worst_status([]), do: {nil, []}

  defp worst_status(hits) do
    hits |> Enum.group_by(& &1.status) |> Enum.max_by(fn {_, v} -> length(v) end)
  end

  # B-3226: the path/status classification, emitted as facts. Sensitive paths
  # are admin/auth/config surfaces; a hit counts only if it SUCCEEDED (2xx) or
  # ERRORED (5xx) — a 404/403 on the same path found nothing.
  defp sensitive_evidence(ip_lines) do
    hits =
      Enum.filter(ip_lines, fn h ->
        # An unrouted request never reached an app, so it cannot have landed.
        h.routed and sensitive_path?(h.path) and (h.status in 200..299 or h.status in 500..599)
      end)

    {length(hits), if(hits == [], do: @probe_evidence, else: @exploit_evidence)}
  end

  defp sensitive_path?(nil), do: false
  defp sensitive_path?(path), do: Regex.match?(@sensitive_path, path)

  defp fresh?(rule, key, now) do
    prefix = "security:#{rule}:#{key}"

    Signal
    |> Ash.Query.filter(fragment("?::text LIKE ?", source_ref, ^"#{prefix}%"))
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:observed_at])
    |> Ash.read!(authorize?: false)
    |> case do
      [] -> true
      [last] -> DateTime.diff(now, last.observed_at) >= @cooldown_s
    end
  rescue
    _ -> true
  end

  defp cap_ok?(now), do: emitted_today(now) < Application.get_env(:ops_center, :edge_signal_daily_cap, @default_daily_cap)

  defp emitted_today(now) do
    midnight = DateTime.truncate(now, :day)

    Signal
    |> Ash.Query.filter(kind == :security and observed_at >= ^midnight)
    |> Ash.count!(authorize?: false)
  rescue
    _ -> 0
  end

  defp victoria_logs, do: Application.get_env(:ops_center, :victoria_logs_client, VictoriaLogsClient)
end

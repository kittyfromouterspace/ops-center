defmodule OpsCenter.Jobs.HostPackageScan do
  @moduledoc """
  B-1434: **vulnerability scanning for the bare-metal hosts.**

  ## The layer nothing was checking

  `DepPackageChecker` covers Hex and npm; `GuestPackageScan` covers the Alpine
  guests. Neither looks at the machines underneath — several hosts, running
  Ubuntu on bare metal and carrying PostgreSQL, PgBouncer, HAProxy,
  VictoriaLogs, WireGuard and Fusebox itself. Until this job their only signal
  was `fleet-package-scan`'s security-pocket count, which answers "are updates
  pending" and never "which CVE, how bad".

  That was the largest blind spot in the programme, and the hosts are the more
  valuable target: they terminate TLS, hold the mesh keys and run the database.

  ## OSV — the premise that was wrong, and the one that replaced it

  This job was built on "OSV has no data for 26.04 (resolute)". That was wrong.
  **OSV keys Ubuntu by release VERSION NUMBER, not codename**, and the codename
  form returns zero for EVERY release — including 24.04, the one the original
  comparison believed worked:

      openssl @ Ubuntu:24.04     -> 168      openssl @ Ubuntu:resolute -> 0
      openssl @ Ubuntu:26.04     -> 121      openssl @ Ubuntu:noble    -> 0

  See `OpsCenter.Security.OsvUbuntu` and B-1477.

  But swapping feeds is NOT a like-for-like change, and that is the more
  important finding. The two sources answer different questions — measured
  against a compute host's real 396-package inventory:

      USN OVAL        "is there a released fix I have not applied?"   ->  1 package
      OSV UBUNTU-CVE  "am I running a version with a known CVE?"      -> 87 packages

  The 86-package gap is the `deferred`/`needed`/`ignored` tail: real
  vulnerabilities with no fix available for this release. A naive port would
  therefore raise 87 alerts per host instead of 1 and bury the actionable one.
  `OsvUbuntu` splits them on the `fixed` event for exactly this reason.

  Filtering OSV the way OVAL filters — `fixed` event present, then a real
  `DebianVersion` gate — gives **4** packages on a compute host where OVAL gives 1:

      python-pip  ...1ubuntu2      -> ...+esm3   (both sources agree)
      curl        8.18.0-1ubuntu2.4 -> ...2.5     (fixed version ABSENT from the OVAL feed)
      vim         ...1ubuntu4.8     -> ...4.9     (fixed version ABSENT from the OVAL feed)
      perl        5.40.1-7ubuntu0.1 -> ...0.2     (in the feed; no finding raised)

  curl and vim are `distro=resolute` — the ORDINARY archive, not Pro — and
  `apt-cache policy` confirms both candidates are installable today. So the
  current path reports the one advisory that cannot be acted on and is silent on
  three that can. Whether the OVAL feed lags or is genuinely narrower is not yet
  settled; that is what the parallel run below is for.

  OVAL remains authoritative for findings here until that soak answers it.
  `osv_parallel_run/2` logs what OSV would have produced so the diff B-1477
  requires accumulates on its own; flip
  `config :ops_center, :host_advisory_source` to `:oval` to silence it.

  ## Source packages

  Advisories name the SOURCE package and the source version that fixes it, so
  the inventory reports `${source:Package}|${source:Version}`. Matching binary
  names (libssh-4 rather than libssh) would silently match almost nothing.

  ## Refusing to act on partial data

  Every abort below is deliberate, and they are the same class of fence as
  B-1426 and B-1430: an empty result must never be mistaken for a clean fleet.

    * OVAL fetch or parse fails for a codename -> every host on that codename
      is skipped entirely. No findings raised, and critically NO resolution,
      so existing alerts are held rather than silently cleared.
    * A host's inventory RPC fails, or it reports no VERSION_CODENAME -> that
      host is skipped, for the same reason.
    * Only hosts that were successfully scanned have their alerts resolved.
  """

  use Oban.Worker, queue: :default, max_attempts: 2

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.HostVulnerable
  alias OpsCenter.Security.DebianVersion
  alias OpsCenter.Security.OsRelease
  alias OpsCenter.Security.OsvDistro
  alias OpsCenter.Security.OsvPypi
  alias OpsCenter.Security.OsvUbuntu
  alias OpsCenter.Security.UbuntuOval

  require Logger

  @oval_base "https://security-metadata.canonical.com/oval"
  @rpc_timeout 30_000
  @fetch_timeout 60_000

  @impl Oban.Worker
  def perform(_job) do
    case safe_read(Server) do
      {:ok, servers} ->
        facts = host_facts_by_server()

        servers
        |> Enum.filter(&scannable?(&1, facts))
        |> scan(facts)

      _ ->
        Logger.warning("HostPackageScan: could not read servers — skipping entirely")
        :ok
    end
  end

  # One read, keyed by server name. Read BEFORE filtering because the facts are
  # what decide whether a non-fusebox host is scannable at all.
  @doc false
  # Public for `HostVulnerableRecheck`, which reuses the same transports.
  def host_facts_by_server do
    case safe_read(HostFact) do
      {:ok, rows} -> Map.new(rows, &{&1.server_name, &1})
      _ -> %{}
    end
  end

  # TWO transports, because "can we RPC to it" was quietly standing in for "is
  # it in scope" (B-1479).
  #
  # The original filter was right about the RPC: scanning on status alone hit
  # the two decommissioned servers and the db voter, producing guaranteed :nodedown
  # failures indistinguishable from a genuinely unreachable host. But it also
  # excluded the db voter from vulnerability scanning ENTIRELY — a db_voter holding a
  # PG replica, a raft vote and every offsite backup, carrying the same
  # vulnerable python-pip as several hosts and raising nothing, because absence from
  # a scan looks exactly like passing it.
  #
  # the db voter and the project nodes already POST their inventory here every two
  # minutes via B-822's host_facts_reporter. So the discriminator is no longer
  # "does it run fusebox" but "is there ANY transport that can answer" — with
  # fusebox preferred where it exists, and a reported inventory otherwise.
  @doc false
  def scannable?(%{status: :online} = server, facts) do
    fusebox?(server) or reported_inventory?(server, facts)
  end

  def scannable?(_server, _facts), do: false

  # B-3043: the declared host type, not a capability-list probe.
  defp fusebox?(server), do: Server.fusebox_backed?(server)

  # An EMPTY packages map is not a reported inventory — it is the attribute
  # default, i.e. a host that has never sent one. Treating it as scannable would
  # mean scanning zero packages and calling the host clean.
  defp reported_inventory?(%{name: name}, facts) do
    case Map.get(facts, name) do
      %{packages: pkgs} when is_map(pkgs) -> map_size(pkgs) > 0
      _ -> false
    end
  end

  defp scan([], _facts) do
    Logger.warning("HostPackageScan: no scannable servers — skipping entirely")
    :ok
  end

  defp scan(servers, facts) do
    inventories = Enum.map(servers, &{&1, inventory(&1, facts)})

    scanned = for {server, {:ok, inv}} <- inventories, do: {server, inv}
    failed = for {server, {:error, reason}} <- inventories, do: {server, reason}

    Enum.each(failed, fn {server, reason} ->
      Logger.warning(
        "HostPackageScan: #{server.name} inventory failed (#{inspect(reason)}) — " <>
          "holding its alerts rather than resolving them"
      )
    end)

    # B-2728: the feed is chosen by DISTRO. Ubuntu: Canonical's OVAL, one fetch
    # per distinct codename. Debian: OSV `Debian:<major>`, which is queried per
    # package set, so per host. Either way a feed that could not be read leaves
    # the host uncovered (its alerts held), never clean.
    feeds =
      scanned
      |> Enum.map(fn {_s, inv} -> feed_for(inv) end)
      |> Enum.filter(&match?({:oval, _}, &1))
      |> Enum.uniq()
      |> Map.new(fn {:oval, codename} = key -> {key, advisories_for(codename)} end)

    {findings, covered} =
      Enum.reduce(scanned, {[], []}, fn {server, inv}, {acc, cov} ->
        case feed_result(feeds, server, inv) do
          {:ok, advisories} ->
            {findings_for(server, inv, advisories) ++ acc, [server.name | cov]}

          {:error, _reason} ->
            {acc, cov}
        end
      end)

    if findings != [] do
      Logger.info("HostPackageScan: submitting #{length(findings)} finding(s)")
      AlertManager.submit_findings(findings)
    end

    {pypi_findings, pypi_covered} = scan_pypi(scanned)

    if pypi_findings != [] do
      Logger.info("HostPackageScan: submitting #{length(pypi_findings)} PyPI finding(s)")
      AlertManager.submit_findings(pypi_findings)
    end

    # The two axes are resolved SEPARATELY and against their own covered sets.
    # Pooling them would let a host whose dpkg scan succeeded resolve its PyPI
    # alerts by absence when the PyPI lookup had failed — silence from one feed
    # clearing another feed's findings, which is the B-1482 shape exactly.
    resolve_fixed(covered, findings, pypi_covered, pypi_findings)

    osv_parallel_run(scanned, findings)

    Logger.info(
      "HostPackageScan: scanned #{length(covered)}/#{length(servers)} host(s), " <>
        "#{length(findings)} outstanding advisory finding(s)"
    )

    :ok
  end

  @doc """
  Which advisory feed scans `inv`: `{:oval, codename}` for Ubuntu (OVAL stays
  authoritative there, OSV runs in parallel — B-1477), `{:osv, release}` for
  Debian, where OSV is the only feed.
  """
  def feed_for(%{distro: "debian"} = inv),
    do: {:osv, %{"name" => "debian", "version_id" => inv[:version_id], "codename" => inv.codename}}

  def feed_for(%{codename: codename}), do: {:oval, codename}

  defp feed_result(feeds, server, inv) do
    case feed_for(inv) do
      {:oval, _} = key ->
        Map.get(feeds, key)

      {:osv, release} ->
        case OsvDistro.advisories(release, inv.packages) do
          {:ok, %{actionable: actionable}} ->
            {:ok, actionable}

          {:error, reason} = err ->
            Logger.warning(
              "HostPackageScan: OSV #{inspect(release["name"])} feed failed for #{server.name} " <>
                "(#{inspect(reason)}) — holding its alerts rather than resolving them"
            )

            err
        end
    end
  end

  @doc false
  def inventory(server, facts) do
    if fusebox?(server) do
      fusebox_inventory(server)
    else
      reported_inventory(server, facts)
    end
  end

  # B-1479: inventory posted by `host_facts_reporter` rather than pulled over
  # RPC. Same shape, so everything downstream is transport-agnostic.
  #
  # Two ways this refuses rather than guesses, both of which would otherwise
  # produce a confidently clean host:
  #
  #   * STALE facts. The reporter runs every two minutes; anything older than
  #     @fact_max_age_s means it has stopped, and a package list from an unknown
  #     time ago is not evidence about the host now.
  #   * NO codename, or a distro we have no feed for. The advisory feed is
  #     selected by distro and release (B-2728, `OsRelease.normalize/1`).
  #     Guessing would check the wrong feed — the same reason
  #     `Fusebox.HostPackages.os_release/0` errors rather than returning a nil
  #     codename.
  @fact_max_age_s 3600

  defp reported_inventory(server, facts) do
    with %{} = fact <- Map.get(facts, server.name),
         :ok <- fact_fresh(fact),
         {:ok, os} <- OsRelease.normalize(ensure_map(fact.os_release)) do
      {:ok,
       %{
         distro: os["name"],
         codename: os["codename"],
         version_id: os["version_id"],
         packages: ensure_map(fact.packages),
         python_packages: map_to_pairs(fact.python_packages),
         python_roots: nil,
         source: :reported
       }}
    else
      nil -> {:error, {:no_host_fact, server.name}}
      {:error, :no_codename} -> {:error, {:no_codename_reported, server.name}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fact_fresh(%{collected_at: %DateTime{} = at}) do
    age = DateTime.diff(DateTime.utc_now(), at, :second)
    if age <= @fact_max_age_s, do: :ok, else: {:error, {:host_fact_stale, age}}
  end

  defp fact_fresh(_), do: {:error, :host_fact_undated}

  # The reported inventory is a JSON object; the fusebox RPC yields a list of
  # pairs. `scan_pypi/1` consumes pairs, so normalise here rather than teaching
  # it two shapes.
  defp map_to_pairs(m) when is_map(m), do: Enum.map(m, fn {k, v} -> {k, v} end)
  defp map_to_pairs(_), do: nil

  defp ensure_map(m) when is_map(m), do: m
  defp ensure_map(_), do: %{}

  defp fusebox_inventory(server) do
    node = FirecrackerManager.fusebox_node_for_host(server.wireguard_ip || server.ip_address)

    case FirecrackerManager.fusebox_rpc(node, Fusebox.HostPackages, :inventory, [], @rpc_timeout) do
      {:ok, %{codename: codename, packages: packages} = inv} when is_binary(codename) ->
        fusebox_inventory_from(inv, codename, packages)

      other ->
        {:error, other}
    end
  end

  # B-2728: fusebox newer than this change reports `:distro` (os-release `ID`);
  # older ones do not, and `OsRelease.normalize/1` infers it only from a
  # codename it knows.
  defp fusebox_inventory_from(inv, codename, packages) do
    case OsRelease.normalize(inv) do
      {:ok, os} ->
        # B-1477: `version_id` ("26.04") has always been in the RPC payload and
        # was being discarded here. OSV keys Ubuntu on it — the codename form
        # returns zero for every release — so carrying it through is the whole
        # prerequisite for the OSV source.
        #
        # B-1478: `python_packages` / `python_roots` are new in fusebox and will
        # be ABSENT when this runs against an older fusebox. Defaulted to nil
        # rather than [] on purpose: an old fusebox has not told us there are no
        # pip packages, it has told us nothing, and those are different answers.
        {:ok,
         %{
           distro: os["name"],
           codename: codename,
           version_id: Map.get(inv, :version_id),
           packages: Map.new(packages),
           python_packages: Map.get(inv, :python_packages),
           python_roots: Map.get(inv, :python_roots)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── B-1478: the pip stack under /usr/local ─────────────────────────────────
  #
  # dpkg cannot see it, so nothing ever had. On several hosts it is roughly fifteen
  # distributions that together ARE the Patroni process — the thing controlling
  # Postgres failover, with a REST API on :8008.
  #
  # Returns `{findings, covered_server_names}`. A host is covered only when its
  # OSV lookup actually succeeded; a failure holds that host's PyPI findings.
  defp scan_pypi(scanned) do
    Enum.reduce(scanned, {[], []}, fn {server, inv}, {findings, covered} ->
      case pypi_for(server, inv) do
        {:ok, host_findings} -> {host_findings ++ findings, [server.name | covered]}
        :skip -> {findings, covered}
      end
    end)
  end

  # An older fusebox does not report the key at all. That is NOT the same as
  # reporting an empty list, and it must not be treated as "no pip packages
  # here" — B-1478's whole point is that absent data was being read as clean.
  defp pypi_for(server, %{python_packages: nil}) do
    Logger.warning(
      "HostPackageScan: #{server.name} reported no python_packages key — fusebox predates " <>
        "B-1478. PyPI coverage for this host is UNKNOWN, not clean; holding its findings."
    )

    :skip
  end

  defp pypi_for(server, %{python_packages: []} = inv) do
    # Empty WITH roots present means the scan found a dist-packages directory and
    # read nothing from it — worth saying out loud rather than filing as clean.
    case Map.get(inv, :python_roots) do
      roots when is_list(roots) and roots != [] ->
        Logger.info(
          "HostPackageScan: #{server.name} has python roots #{inspect(roots)} but zero " <>
            "distributions — verify before trusting this as clean"
        )

      _ ->
        :ok
    end

    {:ok, []}
  end

  defp pypi_for(server, %{python_packages: packages}) when is_list(packages) do
    case OsvPypi.advisories(packages) do
      {:ok, hits} ->
        Logger.info(
          "HostPackageScan: #{server.name} pypi=#{length(packages)} distribution(s), " <>
            "#{length(hits)} affected"
        )

        {:ok, Enum.map(hits, &pypi_finding(server, &1))}

      {:error, reason} ->
        Logger.warning(
          "HostPackageScan: #{server.name} PyPI lookup failed (#{inspect(reason)}) — " <>
            "holding its PyPI alerts rather than resolving them"
        )

        :skip
    end
  end

  defp pypi_for(_server, _inv), do: :skip

  defp pypi_finding(server, hit) do
    %Finding{
      rule_module: HostVulnerable,
      scope_key: "host/#{server.name}/pypi/#{hit.name}@#{hit.version}",
      severity: :warning,
      message:
        "#{server.name}: #{hit.name} #{hit.version} (pip, /usr/local) is affected by " <>
          "#{length(hit.advisory_ids)} advisory(ies): #{Enum.join(hit.advisory_ids, ", ")}",
      metadata: %{
        "server" => server.name,
        "package" => hit.name,
        "normalized_name" => hit.normalized_name,
        "installed_version" => hit.version,
        "ecosystem" => "PyPI",
        "source" => "pip (/usr/local, not dpkg)",
        "advisory_ids" => hit.advisory_ids
      }
    }
  end

  # ── B-1477: OSV parallel run ───────────────────────────────────────────────
  #
  # OVAL stays authoritative for findings until a soak says otherwise; this only
  # logs what OSV WOULD have produced, per B-1477's acceptance criteria. Set
  # `config :ops_center, :host_advisory_source, :oval` to switch it off.
  #
  # The diff that matters is `actionable` — it must match the OVAL findings. The
  # `exposure` count is information OVAL cannot give us at all: CVEs affecting
  # this host with NO fix published for the release. It is deliberately NOT a
  # finding. On a compute host that split is 1 actionable against 86 unfixable, and
  # raising the latter would bury the former.
  defp osv_parallel_run(scanned, findings) do
    if Application.get_env(:ops_center, :host_advisory_source, :both) == :both do
      oval_by_server =
        findings
        |> Enum.group_by(& &1.metadata["server"])
        |> Map.new(fn {server, fs} -> {server, MapSet.new(fs, & &1.metadata["package"])} end)

      Enum.each(scanned, fn {server, inv} -> osv_compare(server, inv, oval_by_server) end)
    end

    :ok
  end

  # Debian has no OVAL to compare against: OSV is already its authoritative feed.
  defp osv_compare(_server, %{distro: "debian"}, _oval_by_server), do: :ok

  defp osv_compare(server, %{version_id: version_id, packages: packages}, oval_by_server) when is_binary(version_id) do
    case OsvUbuntu.advisories(version_id, packages) do
      {:ok, %{actionable: actionable, exposure: exposure}} ->
        osv_pkgs = MapSet.new(actionable, & &1.package)
        oval_pkgs = Map.get(oval_by_server, server.name, MapSet.new())

        only_osv = MapSet.difference(osv_pkgs, oval_pkgs)
        only_oval = MapSet.difference(oval_pkgs, osv_pkgs)

        agreement = if MapSet.equal?(osv_pkgs, oval_pkgs), do: "AGREE", else: "DIFFER"

        Logger.info(
          "HostPackageScan[osv-parallel] #{server.name}: #{agreement} — " <>
            "osv_actionable=#{MapSet.size(osv_pkgs)} oval=#{MapSet.size(oval_pkgs)} " <>
            "only_osv=#{inspect(MapSet.to_list(only_osv))} " <>
            "only_oval=#{inspect(MapSet.to_list(only_oval))} " <>
            "exposure_no_fix_available=#{length(exposure)}"
        )

      {:error, reason} ->
        # Same fence as everywhere else in this job: a source we could not read
        # says nothing. Log and move on — this run changes no behaviour anyway.
        Logger.warning("HostPackageScan[osv-parallel] #{server.name}: skipped (#{inspect(reason)})")
    end
  end

  defp osv_compare(server, _inv, _oval_by_server) do
    Logger.warning(
      "HostPackageScan[osv-parallel] #{server.name}: no version_id in inventory — " <>
        "fusebox is older than B-1477; skipping the comparison"
    )
  end

  # B-1439: Canonical serves the OVAL ONLY as bzip2. The previous comment here
  # claimed the feed was also published uncompressed and fetched the
  # extensionless URL on that basis — but `.../usn.oval.xml` and
  # `.../usn.oval.xml.bz2` return BYTE-IDENTICAL bzip2 (Content-Type
  # application/x-bzip2, magic `BZh`), and `.gz`/`.zip` are 404. Dropping the
  # suffix changed the name and nothing else, so every run handed a compressed
  # stream to an XML parser and `UbuntuOval.parse/1` correctly refused it with
  # {:error, :not_oval}. That refusal is the only reason this surfaced as a
  # warning instead of a permanent silent all-clear — but it also meant the host
  # scan never produced a single finding in production.
  #
  # The tell was in B-1434's own validation note: "203 KB compressed, ~5 MB XML".
  # The fetch was returning 203,776 bytes, and that number read as if it were the
  # XML. The by-hand validation passed because it used an already-decompressed
  # local file, so only the transport was ever wrong.
  #
  # Now fetches the honest `.bz2` URL and decompresses before parsing.
  defp advisories_for(codename) do
    url = "#{@oval_base}/com.ubuntu.#{codename}.usn.oval.xml.bz2"

    with {:ok, %{status: 200, body: body}} <- Req.get(url, receive_timeout: @fetch_timeout),
         {:ok, xml} <- decompress(body),
         {:ok, %{advisories: advisories, kernel_skipped: kernel}} <- UbuntuOval.parse(xml) do
      Logger.info(
        "HostPackageScan: #{codename} feed parsed — #{length(advisories)} advisory row(s), " <>
          "#{kernel} kernel definition(s) not covered"
      )

      {:ok, advisories}
    else
      other ->
        # Held, not cleared. A feed we could not read says nothing about
        # whether the hosts are patched.
        Logger.warning(
          "HostPackageScan: could not load OVAL for #{codename} (#{inspect(other)}) — " <>
            "skipping every host on that release"
        )

        {:error, other}
    end
  end

  @doc """
  B-1439: turn a fetched OVAL payload into XML, whatever Canonical served.

  Dispatches on the payload's own magic rather than on the URL, so the decision
  survives Canonical changing what it serves at a given path — which is exactly
  the assumption that broke here.

    * `BZh...`  — bzip2. Decompressed via `bzcat`; Erlang has no bzip2 and
      Canonical publishes no gzip variant, so shelling out is the realistic
      option. Verified present in the Alpine guest as a busybox applet
      (/usr/bin/bzcat), so this needs no image change.
    * `<...`    — already XML. Passed through, so a future uncompressed feed
      just works.
    * anything else — `{:error, :unrecognised_oval_payload}`.

  FAILS CLOSED on purpose: every error here flows into `advisories_for/1`'s
  existing warn-and-skip branch, which holds the release's alerts rather than
  resolving them. An OVAL feed we cannot read says nothing about whether the
  hosts are patched, and must never be mistaken for a clean fleet (B-1426,
  B-1430, and this job's own abort fences).
  """
  @spec decompress(binary()) :: {:ok, binary()} | {:error, term()}
  def decompress(<<"BZh", _::binary>> = body), do: bunzip2(body)

  def decompress(body) when is_binary(body) do
    if body
       |> binary_part(0, min(byte_size(body), 256))
       |> String.trim_leading()
       |> String.starts_with?("<") do
      {:ok, body}
    else
      {:error, :unrecognised_oval_payload}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  #
  # `path` is built here from `System.tmp_dir()` plus a unique integer and is
  # never derived from user input or from the fetched payload — only the file's
  # CONTENTS come from the network. Flagged Low Confidence solely because the
  # argument is a variable rather than a literal. The file is written and
  # removed in the same function.
  #
  # bzcat reads a file rather than stdin here: System.cmd/3 cannot feed stdin,
  # and the payload is ~200 KB, so a temp file is cheaper than a port dance.
  # System.cmd raises if the binary is absent, so that is rescued into an error
  # tuple — a missing bzcat must skip the release, not crash the scan.
  defp bunzip2(body) do
    path = Path.join(System.tmp_dir() || "/tmp", "oval-#{System.unique_integer([:positive])}.bz2")

    try do
      with :ok <- File.write(path, body),
           {xml, 0} <- System.cmd("bzcat", [path]) do
        {:ok, xml}
      else
        {:error, reason} -> {:error, {:oval_tmp_write_failed, reason}}
        {out, code} -> {:error, {:bzcat_failed, code, String.slice(out, 0, 200)}}
      end
    rescue
      e -> {:error, {:bzcat_unavailable, Exception.message(e)}}
    after
      File.rm(path)
    end
  end

  @doc """
  Findings for one host: advisories whose fixed version is newer than what is
  installed, one per package carrying the worst.

  Public so the match is testable without hosts or a network — this decides
  whether a machine is reported vulnerable, and it is the last place a silent
  wrong answer could hide.
  """
  def findings_for(server, inv, advisories) do
    advisories
    |> Enum.filter(fn a ->
      case Map.fetch(inv.packages, a.package) do
        {:ok, installed} -> DebianVersion.older?(installed, a.fixed_version)
        :error -> false
      end
    end)
    # Several USNs commonly affect one package; collapse to one alert carrying
    # the worst, exactly as DependencyFreshnessCheck does (B-1071) so a critical
    # cannot hide behind a later sibling.
    |> Enum.group_by(& &1.package)
    |> Enum.map(fn {package, group} -> finding(server, inv, package, group) end)
  end

  defp finding(server, inv, package, group) do
    installed = Map.fetch!(inv.packages, package)
    worst = Enum.max_by(group, &(&1.cvss_score || 0.0))
    esm? = Enum.any?(group, &(&1.pocket == :esm_apps))
    usns = group |> Enum.map(& &1.usn) |> Enum.uniq()
    cves = group |> Enum.flat_map(& &1.cves) |> Enum.uniq()

    %Finding{
      rule_module: HostVulnerable,
      scope_key: "host/#{server.name}/#{package}@#{installed}",
      severity: severity(worst.cvss_score),
      message:
        "#{server.name}: #{package} #{installed} is affected by #{usn_phrase(usns)}" <>
          " (fixed in #{worst.fixed_version})" <>
          if(esm?, do: " — ESM/Ubuntu Pro only, apt upgrade will not install it", else: ""),
      metadata: %{
        "server" => server.name,
        "package" => package,
        "installed_version" => installed,
        "fixed_version" => worst.fixed_version,
        # Every USN's fix, not just the worst one's: `HostVulnerableRecheck`
        # may resolve only once the installed version clears ALL of them.
        "fixed_versions" => group |> Enum.map(& &1.fixed_version) |> Enum.uniq(),
        "codename" => inv.codename,
        "distro" => Map.get(inv, :distro, "ubuntu"),
        "pocket" => to_string(worst.pocket),
        "esm_only" => esm?,
        "usns" => usns,
        "cves" => cves,
        "cvss_score" => worst.cvss_score,
        "cvss_rating" => worst.severity,
        "html_url" => worst.url
      }
    }
  end

  defp usn_phrase([one]), do: one
  defp usn_phrase(many), do: "#{length(many)} advisories (#{Enum.join(many, ", ")})"

  # Mirrors B-1432: the real band, so a critical is visible at a glance. This
  # rule is :notify, so a higher severity still pages nobody.
  defp severity(score) when is_float(score) and score >= 9.0, do: :critical
  defp severity(score) when is_float(score) and score < 4.0, do: :info
  defp severity(_), do: :warning

  # Resolve host alerts whose advisory is gone — the host was patched.
  #
  # Fenced the same way as B-1430: only hosts actually COVERED this run (their
  # inventory read AND their feed parsed) may have alerts resolved. A host we
  # failed to scan is UNKNOWN, not clean, so its alerts are held.
  defp resolve_fixed(covered, findings, pypi_covered, pypi_findings) do
    if covered == [] do
      Logger.warning("HostPackageScan: no host fully scanned (dpkg) — resolving no dpkg alerts")
    end

    if pypi_covered == [] do
      Logger.warning("HostPackageScan: no host scanned for PyPI — resolving no PyPI alerts")
    end

    active = active_alerts()

    stale =
      stale_alerts(active, MapSet.new(covered), findings, :dpkg) ++
        stale_alerts(active, MapSet.new(pypi_covered), pypi_findings, :pypi)

    Enum.each(stale, fn key ->
      Logger.info("HostPackageScan: resolving host_vulnerable/#{key} — the gap has closed")
    end)

    Monitoring.resolve_scoped(HostVulnerable, stale)
  end

  @doc """
  Active host alerts this run has shown to be fixed.

  Pure and public for the same reason as B-1430's equivalent: the branches that
  matter are the ones deciding NOT to resolve, and no happy-path test reaches
  them.
  """
  def stale_alerts(active, covered, findings, axis \\ :dpkg) do
    still_firing = MapSet.new(findings, & &1.scope_key)

    active
    |> Enum.filter(&ours?(&1, covered, axis))
    |> Enum.reject(&MapSet.member?(still_firing, &1.service_name))
    |> Enum.map(& &1.service_name)
  end

  # Two scope shapes share the `host_vulnerable` alert type and must NOT resolve
  # each other:
  #
  #   host/<server>/<package>@<version>        dpkg  (B-1434)
  #   host/<server>/pypi/<package>@<version>   pip   (B-1478)
  #
  # Each axis resolves only its own shape, and only for hosts THAT axis covered.
  # Without the split, a run whose PyPI lookup failed would still resolve every
  # PyPI alert on any host whose dpkg scan had succeeded — one feed's silence
  # clearing another feed's findings.
  defp ours?(%{alert_type: :host_vulnerable, service_name: name}, covered, axis) do
    case String.split(name, "/", parts: 4) do
      ["host", server, "pypi", _rest] -> axis == :pypi and MapSet.member?(covered, server)
      ["host", server, _rest] -> axis == :dpkg and MapSet.member?(covered, server)
      _ -> false
    end
  end

  defp ours?(_alert, _covered, _axis), do: false

  defp active_alerts do
    case Alert.active(authorize?: false) do
      {:ok, alerts} -> alerts
      _ -> []
    end
  end

  defp safe_read(resource) do
    Ash.read(resource, authorize?: false)
  rescue
    _ -> :error
  end
end

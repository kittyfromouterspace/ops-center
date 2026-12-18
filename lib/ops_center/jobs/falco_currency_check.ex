defmodule OpsCenter.Jobs.FalcoCurrencyCheck do
  @moduledoc """
  B-1444: **is Falco current?** — the detection ruleset and the engine.

  ## Treating the detector as a dependency

  The vuln-scanning programme's shape is: fetch an upstream feed, compare it to
  an installed inventory, raise a finding, resolve it when the gap closes. Falco
  fits that shape exactly, on two axes with different transports:

    * RULES  — an OCI artifact. `/etc/falco/falco_rules.version` (written by
      Ansible, B-1441) against the tag list on ghcr.
    * ENGINE — an apt package, so it is already in `HostPackages.inventory/0`
      as `falco`, alongside every other installed source package.

  Neither axis is covered by anything that exists. `MajorVersionAvailable`
  watches apt majors only — and Falco's 0.43.1 → 0.44.1 is a MINOR, which was
  fine while minors rolled on their own and stopped being fine the moment
  B-1441 pinned the engine. `FalcoSilent` covers liveness, not currency.

  ## Detect automatically, apply deliberately

  This job never changes anything. `falcoctl-artifact-follow` stays masked: it
  was the wrong DELIVERY mechanism, not the wrong idea, because it hot-swapped
  detection rules on production hosts unattended and left the fleet in per-host
  drift (B-836/B-873). The same discipline as everywhere else here —
  `DepPackageChecker` reports that hackney is vulnerable; it does not bump it.

  ## Refusing to act on partial data

  Every abort is deliberate and mirrors `HostPackageScan`:

    * the registry fetch fails → NOTHING is compared and nothing is resolved,
      on any host. "Cannot reach ghcr" must never read as "we are current".
    * a host's RPC fails → that host is skipped and its alerts are HELD, never
      resolved, because an unreachable host says nothing about its versions.
    * a host has no version file (provisioned before B-1441) → reported as
      unknown, which is a finding, not silence.

  Only hosts actually inspected have their alerts resolved.
  """

  use Oban.Worker, queue: :default, max_attempts: 2

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.FalcoStale
  alias OpsCenter.Security.FalcoRegistry

  require Ash.Query
  require Logger

  @rpc_timeout 30_000

  @impl Oban.Worker
  def perform(_job) do
    case FalcoRegistry.latest_rules_version() do
      {:ok, latest} ->
        run(latest)

      {:error, reason} ->
        # HOLD. Comparing against nothing would clear every alert on the board.
        Logger.warning(
          "FalcoCurrencyCheck: could not read the upstream ruleset index (#{inspect(reason)}) — " <>
            "resolving nothing and reporting nothing"
        )

        :ok
    end
  end

  defp run(latest) do
    case safe_read(Server) do
      {:ok, servers} ->
        servers |> Enum.filter(&scannable?/1) |> check(latest)

      _ ->
        Logger.warning("FalcoCurrencyCheck: could not read servers — skipping entirely")
        :ok
    end
  end

  # Same discriminator as HostPackageScan: only hosts that actually run fusebox
  # can be inspected, so decommissioned rows and non-fusebox hosts do not turn
  # into guaranteed :nodedown "failures" indistinguishable from a real outage.
  # B-3043: asked of the declared host type.
  defp scannable?(%{status: :online} = server), do: Server.fusebox_backed?(server)

  defp scannable?(_), do: false

  defp check([], _latest) do
    Logger.warning("FalcoCurrencyCheck: no scannable servers — skipping entirely")
    :ok
  end

  defp check(servers, latest) do
    probed = Enum.map(servers, &{&1, versions(&1)})

    for {server, {:error, reason}} <- probed do
      Logger.warning(
        "FalcoCurrencyCheck: #{server.name} probe failed (#{inspect(reason)}) — " <>
          "holding its alerts rather than resolving them"
      )
    end

    inspected = for {server, {:ok, v}} <- probed, do: {server, v}

    findings = Enum.flat_map(inspected, fn {server, v} -> findings_for(server, v, latest) end)
    covered = Enum.map(inspected, fn {server, _v} -> server.name end)

    if findings != [] do
      Logger.info("FalcoCurrencyCheck: submitting #{length(findings)} finding(s)")
      AlertManager.submit_findings(findings)
    end

    resolve_current(covered, findings)

    Logger.info(
      "FalcoCurrencyCheck: checked #{length(covered)}/#{length(servers)} host(s) against " <>
        "rules #{latest} — #{length(findings)} stale finding(s)"
    )

    :ok
  end

  @doc """
  Findings for one host. Public so the comparison is testable without hosts or
  a network — this is the last place a silent wrong answer could hide.

  A missing ruleset version is reported rather than skipped: a host provisioned
  before B-1441 has no version file, and "we cannot tell" is exactly the state
  that should be visible.
  """
  @spec findings_for(map(), map(), String.t()) :: [Finding.t()]
  def findings_for(server, versions, latest) do
    rules =
      case versions.rules do
        nil ->
          [
            finding(
              server,
              "rules",
              "unknown",
              "#{server.name}: Falco ruleset version is unknown — no " <>
                "/etc/falco/falco_rules.version. The host predates B-1441 or was not " <>
                "reached by Ansible, so its detection currency cannot be established."
            )
          ]

        installed ->
          if FalcoRegistry.behind?(installed, latest) do
            [
              finding(
                server,
                "rules",
                installed,
                "#{server.name}: Falco detection rules #{installed} are behind upstream " <>
                  "#{latest}. Detections do not update on their own here — " <>
                  "falcoctl-artifact-follow is masked by design."
              )
            ]
          else
            []
          end
      end

    rules ++ engine_findings(server, versions)
  end

  # The engine is compared against the apt CANDIDATE the host itself reports,
  # not against a hardcoded number: apt already knows what is available, and
  # duplicating that here would go stale the same way the rules did.
  defp engine_findings(_server, %{engine: nil}), do: []
  defp engine_findings(_server, %{engine_candidate: nil}), do: []

  defp engine_findings(server, %{engine: installed, engine_candidate: candidate}) do
    if FalcoRegistry.behind?(installed, candidate) do
      [
        finding(
          server,
          "engine",
          installed,
          "#{server.name}: Falco engine #{installed} is behind the available #{candidate}. " <>
            "It is pinned (falco_version, B-1441) so apt will not move it — bumping the pin " <>
            "is a deliberate change, and leaving it forever is how the rules went stale."
        )
      ]
    else
      []
    end
  end

  defp finding(server, component, installed, message) do
    %Finding{
      rule_module: FalcoStale,
      scope_key: "falco/#{server.name}/#{component}",
      severity: :warning,
      message: message,
      metadata: %{
        "server" => server.name,
        "component" => component,
        "installed" => installed
      }
    }
  end

  defp versions(server) do
    node = FirecrackerManager.fusebox_node_for_host(server.wireguard_ip || server.ip_address)

    with {:ok, rules} <- rules_version(node),
         {:ok, engine, candidate} <- engine_version(node) do
      {:ok, %{rules: rules, engine: engine, engine_candidate: candidate}}
    end
  end

  defp rules_version(node) do
    node
    |> FirecrackerManager.fusebox_rpc(
      Fusebox.HostPackages,
      :falco_rules_version,
      [],
      @rpc_timeout
    )
    |> decode_rules_version()
  end

  defp engine_version(node) do
    node
    |> FirecrackerManager.fusebox_rpc(Fusebox.HostPackages, :apt_policy, ["falco"], @rpc_timeout)
    |> decode_engine()
  end

  @doc """
  Decode the ruleset-version RPC reply.

  `fusebox_rpc/5` returns the remote function's value UNWRAPPED — it only turns
  `:badrpc` into `{:error, binary}`. Getting that wrong is not hypothetical: the
  first version of this job matched `{:ok, {:ok, version}}`, so EVERY host fell
  through to the error branch and it reported "checked 0/4 host(s)". The fence
  held — it resolved nothing rather than declaring the fleet current — but the
  check itself was inert. Pure and public precisely because that bug lived in a
  spot no test could reach.

  `{:ok, nil}` is an INSPECTED host whose ruleset version is unknown, which is a
  reportable finding. `{:error, _}` is an UNINSPECTED host, whose alerts must be
  held. The two are told apart by shape: the remote function's own errors are
  atoms, a transport failure is `{:error, binary}`.
  """
  @spec decode_rules_version(term()) :: {:ok, String.t() | nil} | {:error, term()}
  def decode_rules_version({:ok, version}) when is_binary(version), do: {:ok, version}
  def decode_rules_version({:error, :enoent}), do: {:ok, nil}
  def decode_rules_version({:error, :empty}), do: {:ok, nil}
  def decode_rules_version(other), do: {:error, {:rules_version, other}}

  @doc """
  Decode the apt-policy RPC reply. Same unwrapping contract as
  `decode_rules_version/1`.
  """
  @spec decode_engine(term()) :: {:ok, String.t() | nil, String.t() | nil} | {:error, term()}
  def decode_engine({:ok, %{installed: installed, candidate: candidate}}), do: {:ok, installed, candidate}

  def decode_engine(other), do: {:error, {:engine_version, other}}

  defp resolve_current([], _findings) do
    Logger.warning("FalcoCurrencyCheck: no host inspected — resolving nothing")
    :ok
  end

  defp resolve_current(covered, findings) do
    stale = resolvable(active_alerts(), MapSet.new(covered), findings)

    for key <- stale do
      Logger.info("FalcoCurrencyCheck: resolving falco_stale/#{key} — host is current")
    end

    Monitoring.resolve_scoped(FalcoStale, stale)
  end

  @doc """
  Active alerts this run has shown to be current.

  Pure and public for the same reason as B-1430's equivalent: the branches that
  matter are the ones deciding NOT to resolve, and no happy-path test reaches
  them.
  """
  @spec resolvable([map()], MapSet.t(String.t()), [Finding.t()]) :: [String.t()]
  def resolvable(active, covered, findings) do
    still_firing = MapSet.new(findings, & &1.scope_key)

    active
    |> Enum.filter(&ours?(&1, covered))
    |> Enum.reject(&MapSet.member?(still_firing, &1.service_name))
    |> Enum.map(& &1.service_name)
  end

  defp ours?(%{alert_type: :falco_stale, service_name: name}, covered) do
    case String.split(name, "/", parts: 3) do
      ["falco", server, _component] -> MapSet.member?(covered, server)
      _ -> false
    end
  end

  defp ours?(_alert, _covered), do: false

  defp active_alerts do
    Alert
    |> Ash.Query.filter(alert_type == :falco_stale and status == :active)
    |> Ash.read(authorize?: false)
    |> case do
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

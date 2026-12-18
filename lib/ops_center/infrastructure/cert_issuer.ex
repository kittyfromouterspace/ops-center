defmodule OpsCenter.Infrastructure.CertIssuer do
  @moduledoc """
  B-1335: on-demand Let's Encrypt issuance for project domains, without an
  Ansible run.

  The Ansible haproxy role issues a cert for every domain declared in the
  inventory at play-run time (`roles/haproxy/tasks/main.yml`, the B-1000 loop)
  and the renewal cron keeps EXISTING lineages current — but a domain added at
  runtime (a community claiming `community.example.org` through the
  other_app admin) got no certificate until somebody remembered to run
  Ansible. This module asks the ACME authority host to run the SAME certbot
  invocation, over Fusebox RPC:

    * `Fusebox.Certbot.issue/2` holds flags identical to the Ansible task
      (`--standalone --http-01-port 8888 --keep-until-expiring --key-type ecdsa`
      + deploy hook), so a cert issued here renews on the existing cron exactly
      like an Ansible-issued one;
    * the deployed hook (`/usr/local/bin/certbot-haproxy-deploy`) then does the
      rest: builds `/etc/haproxy/certs/<domain>.pem`, reloads the authority's
      HAProxy, and distributes the pem to the peer edge via
      `Fusebox.HAProxy.distribute_cert/1`.

  ## B-1495: why RPC and not ssh

  This module originally shelled out to `ssh` (`FirecrackerManager.ssh_streaming/3`)
  to reach the authority. ops_center runs inside a Firecracker VM, and that VM
  has no ssh client, no `/root/.ssh/host_key`, and no routable address for
  `a compute host` — so every call returned `{:command_not_found, "ssh not found in
  PATH"}` and NO runtime-added domain ever got a certificate. The symptom hid
  for as long as it did because the affected domains were Cloudflare-fronted;
  `fertil.pt`, whose apex points straight at the origin, served the fleet's
  default cert (`ops-center.example.org`) and failed TLS outright.

  Routing has always travelled over Fusebox RPC (`HAProxyConfigSync`). Issuance
  now travels the same path, so a domain cannot be routed by a transport that
  works and certified by one that does not.

  http-01 ONLY. Wildcards and `_`-prefixed DNS helpers are rejected with the
  same reasoning as the Ansible loop (http-01 cannot validate a literal `*.`
  name). The authority's HAProxy already forwards `/.well-known/acme-challenge/`
  from every edge to certbot (`is_acme` ACL → `be_certbot`), so the only
  external prerequisite is the domain's DNS pointing at an edge;
  `dns_ready?/1` checks that.
  """

  alias OpsCenter.Infrastructure.FirecrackerManager, as: FC
  alias OpsCenter.Infrastructure.HAProxyConfigSync

  require Logger

  # Authority host + ACME parameters mirror the Ansible haproxy role defaults
  # (`haproxy_acme_authority`, `haproxy_acme_http01_port`, `haproxy_acme_email`).
  @default_http01_port 8888
  # B-4729 scrub: ACME contact defaults via OpsCenter.Site.acme_email/0
  # (config :ops_center, :acme_email) — no real domain baked in.

  # Longer than `Fusebox.Certbot`'s own 120s bound, so a wedged certbot comes
  # back as that module's structured `{:error, :timeout}` rather than an opaque
  # `{:badrpc, :timeout}` here. Still inside `IssueCertificate`'s 5-minute job
  # timeout.
  @rpc_timeout 150_000
  @rpc_retries 1

  # One or more dot-separated labels: alphanumeric, may contain inner hyphens.
  # Deliberately excludes `*` and `_` (http-01 cannot validate either) and any
  # shell metacharacter. The name now crosses an RPC to `Fusebox.Certbot`, which
  # re-validates and builds an argv rather than a shell string — this is the
  # first of the two fences, not the only one.
  @domain_regex ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+\z/

  @doc """
  Normalize a user-ENTERED domain to the apex it means: strips scheme, path,
  port, `www.` prefix and trailing dot, then validates against what http-01 can
  actually issue for. Returns `{:ok, host}` or `{:error, reason}`.

  An admin who types `www.example.com` into the domain field means the site at
  `example.com`, so the `www.` comes off here and the controller re-adds it as
  the second half of the `[apex, "www." <> apex]` pair. Use this ONLY on input.
  To certify a name, use `normalize_host/1` — see the warning there.
  """
  @spec normalize_domain(term()) ::
          {:ok, String.t()} | {:error, :invalid_domain | :http01_cannot_validate}
  def normalize_domain(domain) when is_binary(domain) do
    domain
    |> String.trim()
    |> String.downcase()
    |> strip_scheme_path_port()
    |> String.replace_prefix("www.", "")
    |> validate_host()
  end

  def normalize_domain(_), do: {:error, :invalid_domain}

  @doc """
  Validate a host we are about to CERTIFY, leaving `www.` intact.

  B-1495: `issue/1` and `revoke/1` used `normalize_domain/1`, which strips
  `www.`. Every `www.<apex>` issuance therefore re-issued the APEX certificate
  and returned `:ok` — so `ProjectDomainsController`'s deliberate `[apex,
  "www." <> apex]` pair policy was defeated one layer down, and
  `CertificateStatus` recorded a success for a name that had no certificate.
  Measured on `www.fertil.pt` 2026-09-11: `:ok`, no `www.fertil.pt` lineage
  under /etc/letsencrypt, no pem on either edge.

  Once a name reaches issuance it is an exact host, not a user's shorthand:
  `www.example.com` and `example.com` are two certificates, and the whole point
  of the pair is that a visitor typing either one gets a valid handshake.
  """
  @spec normalize_host(term()) ::
          {:ok, String.t()} | {:error, :invalid_domain | :http01_cannot_validate}
  def normalize_host(domain) when is_binary(domain) do
    domain
    |> String.trim()
    |> String.downcase()
    |> strip_scheme_path_port()
    |> validate_host()
  end

  def normalize_host(_), do: {:error, :invalid_domain}

  defp validate_host(candidate) do
    candidate = String.trim_trailing(candidate, ".")

    cond do
      candidate == "" ->
        {:error, :invalid_domain}

      String.starts_with?(candidate, "*.") or String.starts_with?(candidate, "_") ->
        {:error, :http01_cannot_validate}

      byte_size(candidate) > 253 ->
        {:error, :invalid_domain}

      Regex.match?(@domain_regex, candidate) ->
        {:ok, candidate}

      true ->
        {:error, :invalid_domain}
    end
  end

  @doc "`normalize_host/1` plus a boolean for callers that just need a gate."
  @spec valid_domain?(term()) :: boolean()
  def valid_domain?(domain) do
    match?({:ok, _}, normalize_host(domain))
  end

  @doc """
  Does the name resolve at all? The EXPECTED false case is an admin adding a
  domain whose registrar records are still propagating — the issuer job backs
  off and retries rather than burning a certbot attempt against a name Let's
  Encrypt would refuse anyway.
  """
  @spec dns_ready?(String.t()) :: boolean()
  def dns_ready?(domain) when is_binary(domain) do
    match?({:ok, _}, :inet.getaddrs(String.to_charlist(domain), :inet))
  end

  @doc """
  Issue (or keep current) a Let's Encrypt cert for `domain` on the ACME
  authority host. Idempotent: `--keep-until-expiring` makes certbot a no-op
  when a valid lineage already exists. Returns `:ok` or `{:error, term()}`.
  """
  @spec issue(String.t()) :: :ok | {:error, term()}
  def issue(domain) do
    case normalize_host(domain) do
      {:ok, d} ->
        host = authority_host()
        Logger.info("CertIssuer: issuing cert for #{d} on #{host}")

        opts = [http01_port: acme_http01_port(), email: acme_email()]

        case call_fusebox(host, :issue, [d, opts]) do
          :ok ->
            Logger.info("CertIssuer: cert issued for #{d} (#{host})")
            :ok

          {:error, reason} ->
            Logger.warning("CertIssuer: certbot failed for #{d}: #{failure(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Best-effort takedown of a domain's certificate (B-1335 acceptance: takedown
  removes the row AND the cert): deletes the LE lineage and the pem on the
  authority, and the pem on every HAProxy edge, reloading each. Routing removal
  is the caller's job (the domain leaves `Project.domains`); this only stops us
  serving (an about-to-be-orphaned) cert for a name we no longer host. Every
  step is non-fatal — a host that is down simply keeps a pem for a name that no
  longer routes.
  """
  @spec revoke(String.t()) :: :ok
  def revoke(domain) do
    case normalize_host(domain) do
      {:ok, d} ->
        hosts = Enum.uniq([authority_host() | HAProxyConfigSync.haproxy_edge_servers()])

        Enum.each(hosts, fn host ->
          case call_fusebox(host, :revoke, [d]) do
            :ok ->
              Logger.info("CertIssuer: revoked #{d} on #{host}")

            {:error, reason} ->
              Logger.warning("CertIssuer: revoke #{d} on #{host} failed: #{failure(reason)}")
          end
        end)

        :ok

      {:error, _} ->
        :ok
    end
  end

  # ── Internals ─────────────────────────────────────────────────────────

  # Same shape as HAProxyConfigSync.register_with_retry/3 — connect first, and
  # treat `:badrpc` as worth one reconnect: a fusebox node the control plane has
  # not spoken to recently is a routine cold connection, not a failure.
  defp call_fusebox(host, fun, args, retries \\ @rpc_retries) do
    node = FC.fusebox_node(host)
    FC.ensure_connected(node)

    case :rpc.call(node, Fusebox.Certbot, fun, args, @rpc_timeout) do
      :ok ->
        :ok

      {:badrpc, reason} when retries > 0 ->
        Logger.warning("CertIssuer: :badrpc #{inspect(reason)} on #{node}; reconnect+retry")
        Node.disconnect(node)
        Process.sleep(1_000)
        call_fusebox(host, fun, args, retries - 1)

      {:badrpc, reason} ->
        {:error, {:rpc_failed, host, reason}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected, other}}
    end
  end

  defp failure({code, output}) when is_integer(code),
    do: "exit #{code}: #{output |> IO.iodata_to_binary() |> String.trim()}"

  defp failure(reason), do: inspect(reason)

  defp authority_host, do: Application.get_env(:ops_center, :acme_authority) || OpsCenter.Topology.default_server()

  defp acme_http01_port, do: Application.get_env(:ops_center, :acme_http01_port, @default_http01_port)

  defp acme_email, do: OpsCenter.Site.acme_email()

  defp strip_scheme_path_port(raw) do
    case String.split(raw, "://", parts: 2) do
      [_no_scheme] ->
        raw |> String.split("/", parts: 2) |> List.first() |> strip_port()

      [_scheme, rest] ->
        rest |> String.split("/", parts: 2) |> List.first() |> strip_port()
    end
  end

  defp strip_port(host), do: host |> String.split(":", parts: 2) |> List.first()
end

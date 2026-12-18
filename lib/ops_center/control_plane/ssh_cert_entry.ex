defmodule OpsCenter.ControlPlane.SshCertEntry do
  @moduledoc """
  MCP-facing surface for short-lived host-SSH certificates (B-2828, H9-P3).

  This resource has no data layer — it exists only to expose the `mint`
  generic action as the `mint_host_ssh_cert` MCP tool (AshAi `tool` macro in
  `OpsCenter.Domain`), delegating to `OpsCenter.ControlPlane.SshCertSigner`.

  Why an MCP tool and not an ambient credential: coder sessions run arbitrary
  code (B-1972 scrubbed INTERNAL_API_TOKEN and every fleet secret from their
  env for exactly this reason), so a mint must be a DELIBERATE, audited,
  policy-visible call — never ambient. The minted credential is bounded by
  construction: principal `ops-agent` only (NOPASSWD sudo service account;
  root and human accounts are unreachable from a minted cert), TTL ≤ 4h,
  signed by the fleet SSH user CA whose private half lives in ops_center's
  bundle-delivered runtime env.

  Auth (B-4837): admin actors only. The cert grants NOPASSWD sudo on every
  host, so it is gated like the other operator write tools. Every mint records
  the real actor (its id is embedded in the certificate key id, so host sshd
  logs name it) alongside the caller-supplied identity argument.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.ControlPlane.SshCertSigner

  actions do
    action :mint, :string do
      description "Mint a short-lived host-SSH certificate for the ops-agent principal. Returns the certificate body. Observation path: every mint is recorded by the SshCertSigner audit log (VictoriaLogs, service ops_center) — there is no cert-list read tool."

      argument :pubkey, :string do
        allow_nil? false

        description "The caller's OpenSSH public key line (one line, e.g. the contents of a freshly generated id_ed25519.pub)."
      end

      argument :identity, :string do
        allow_nil? true

        description ~s{Audit identity — the run/session the cert is for (e.g. "coder-run-123"). Recorded on every mint.}
      end

      argument :ttl_seconds, :integer do
        allow_nil? true

        description "Validity in seconds. Default 3600; hard cap 14400 (4h) — the credential dies at expiry."
      end

      run fn input, context ->
        opts =
          [actor_id: actor_id(context)]
          |> then(
            &if input.arguments[:identity],
              do: Keyword.put(&1, :identity, input.arguments.identity),
              else: &1
          )
          |> then(
            &if input.arguments[:ttl_seconds],
              do: Keyword.put(&1, :ttl_seconds, input.arguments.ttl_seconds),
              else: &1
          )

        case SshCertSigner.sign(input.arguments.pubkey, opts) do
          {:ok, cert, meta} ->
            {:ok,
             """
             Certificate minted (principal #{meta.principal}, identity #{meta.identity}, valid #{meta.valid_for}s).

             Use:
               1. Save the certificate as <your_key>-cert.pub (next to the private key you generated).
               2. ssh -p #{Application.get_env(:ops_center, :host_ssh_port, 22)} -i <your_key> ops-agent@<host> — the cert authenticates as ops-agent (NOPASSWD sudo).
               3. The cert expires; a long run must re-mint.

             #{cert}
             """}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  policies do
    policy action_type(:action) do
      # B-4837: a minted cert is root-equivalent on every host. Admins only —
      # the HTTP route needs an ssh_cert_minter grant, and this MCP path must
      # be no weaker.
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  defp actor_id(%{actor: %{id: id}}) when is_binary(id), do: id
  defp actor_id(_), do: nil
end

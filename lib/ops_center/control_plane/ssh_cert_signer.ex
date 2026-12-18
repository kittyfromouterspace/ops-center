defmodule OpsCenter.ControlPlane.SshCertSigner do
  @moduledoc """
  Signs short-lived OpenSSH user certificates for the `ops-agent` principal
  (B-2829, H9-P2) — the fleet SSH user CA's private half lives in ops_center's
  runtime env (`FLEET_SSH_USER_CA`, delivered via the ops_center project's
  BUNDLE secret binding, applied in-memory at boot, never on disk).

  Callers: `POST /api/internal/ssh-cert` (bearer-authenticated). coding_agent
  coder sessions mint a cert per run; `ssh_mutation` is policy-forbidden for
  the ops agent, so this channel is the ONLY path an agent has to hosts.

  Why `ssh-keygen` with a temp file: OpenSSH certificate signing has no
  Erlang-native implementation (:public_key knows nothing about ssh certs),
  and the signer must run inside the ops_center VM (openssh-client is a
  release dep of the base image). The CA material lives in PrivateTmp files
  for the duration of one `ssh-keygen -s` invocation (0600, unlinked in a
  `finally`-style after-block) — milliseconds of lifetime, isolated from other
  processes by the VM boundary.

  Contract:
    * principal is ALWAYS `ops-agent` — a cert minted here can never log in as
      root or a human;
    * validity default 1h, hard-capped at 4h;
    * identity records the caller-provided context (run id) for audit;
    * fail-closed: no CA configured → `{:error, :ca_not_configured}`.
  """

  require Logger

  @principal "ops-agent"
  @default_ttl_seconds 3600
  @max_ttl_seconds 14_400
  @identity_format ~r/^[a-zA-Z0-9._:@-]{1,128}$/

  @doc """
  Sign `pubkey` for the `ops-agent` principal.

  `opts`: `:ttl_seconds` (default 3600, max 14400), `:identity`
  (audit string, default "ops-agent").

  Returns `{:ok, cert_body, metadata}` or `{:error, reason}`:
    * `:ca_not_configured` — FLEET_SSH_USER_CA unset (fail closed)
    * `:invalid_pubkey` — ssh-keygen could not parse the key
    * `:ttl_too_long` — beyond the hard cap
  """
  @spec sign(String.t(), keyword()) ::
          {:ok, String.t(), %{principal: String.t(), identity: String.t(), valid_for: pos_integer()}}
          | {:error, term()}
  def sign(pubkey, opts \\ []) when is_binary(pubkey) do
    ca_key = Application.get_env(:ops_center, :fleet_ssh_user_ca)

    if is_binary(ca_key) and ca_key != "" do
      with :ok <- validate_ttl(opts),
           {:ok, identity} <- validate_identity(opts) do
        do_sign(ca_key, pubkey, opts, identity)
      end
    else
      Logger.error("SshCertSigner: FLEET_SSH_USER_CA not configured — failing closed")
      {:error, :ca_not_configured}
    end
  end

  defp validate_ttl(opts) do
    ttl = Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)

    if is_integer(ttl) and ttl > 0 and ttl <= @max_ttl_seconds do
      :ok
    else
      {:error, :ttl_too_long}
    end
  end

  # ssh-keygen itself is the pubkey parser: `-l` on garbage exits non-zero.
  # This also normalises acceptance to exactly what sshd will accept later.
  # Runs against the written pub file (System.cmd has no stdin option).
  defp validate_pubkey_file(pub_path) do
    {out, code} = System.cmd("ssh-keygen", ["-l", "-f", pub_path], stderr_to_stdout: true)

    if code == 0 do
      Logger.debug("SshCertSigner: pubkey ok (#{String.trim(out)})")
      :ok
    else
      {:error, :invalid_pubkey}
    end
  end

  defp validate_identity(opts) do
    identity = Keyword.get(opts, :identity, "ops-agent")

    if Regex.match?(@identity_format, identity) do
      {:ok, identity}
    else
      {:error, :invalid_identity}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  #
  # The File operations below touch ONLY a PrivateTmp directory this function
  # itself generates (`/tmp/ssh-cert-<unique>`, 0700): the CA material exists
  # there for the duration of one ssh-keygen call and is unlinked in the
  # after-block. No component of the path arrives from outside the process.
  # The minting tests (principal/validity pinned via ssh-keygen -L) and the
  # fail-closed tests fail if this contract stops holding.
  defp do_sign(ca_key, pubkey, opts, identity) do
    ttl = Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)
    dir = Path.join(System.tmp_dir!(), "ssh-cert-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    # The CA material must not outlive the call, whatever happens above.
    try do
      ca_path = Path.join(dir, "user_ca")
      pub_path = Path.join(dir, "agent.pub")
      File.write!(ca_path, ca_key <> "\n")
      File.chmod!(ca_path, 0o600)
      File.write!(pub_path, normalize_pubkey(pubkey))

      with :ok <- validate_pubkey_file(pub_path) do
        # Absolute timestamps: unambiguous across OpenSSH versions (a bare
        # relative value would be "valid from that moment forever" on some
        # versions — exactly wrong for a short-lived credential).
        now = DateTime.utc_now()
        fmt = "%Y%m%d%H%M%S"

        validity =
          "#{Calendar.strftime(now, fmt)}:#{Calendar.strftime(DateTime.shift(now, second: ttl), fmt)}"

        key_id = key_id(identity, Keyword.get(opts, :actor_id))

        args =
          ["-s", ca_path, "-I", key_id, "-n", @principal, "-V", validity] ++
            source_address_opts() ++ [pub_path]

        case System.cmd("ssh-keygen", args, stderr_to_stdout: true) do
          {_, 0} ->
            # OpenSSH strips a trailing .pub from the pubkey path before
            # appending -cert.pub (agent.pub -> agent-cert.pub).
            cert_path =
              if String.ends_with?(pub_path, ".pub"),
                do: String.trim_trailing(pub_path, ".pub") <> "-cert.pub",
                else: pub_path <> "-cert.pub"

            cert = File.read!(cert_path)

            Logger.info("SshCertSigner: minted cert",
              identity: identity,
              key_id: key_id,
              actor_id: Keyword.get(opts, :actor_id),
              ttl: ttl
            )

            {:ok, String.trim_trailing(cert), %{principal: @principal, identity: identity, valid_for: ttl}}

          {out, code} ->
            Logger.error("SshCertSigner: ssh-keygen failed", exit_code: code, output: out)
            {:error, {:sign_failed, out}}
        end
      end
    after
      File.rm_rf(dir)
    end
  end

  # Accept with or without a trailing newline; ssh-keygen wants one line.
  defp normalize_pubkey(pubkey), do: String.trim_trailing(pubkey) <> "\n"

  # B-4837: the key id names the actor that asked for the cert, so host sshd
  # logs ("ID ... (serial ...)") attribute every login to a real account, not
  # only to the caller-supplied identity string.
  defp key_id(identity, nil), do: identity
  defp key_id(identity, actor_id), do: "#{identity}:actor-#{actor_id}"

  # Optional `-O source-address=<cidr,...>`: when the installation configures
  # its management network, a leaked cert is useless from anywhere else.
  defp source_address_opts do
    case Application.get_env(:ops_center, :ssh_cert_source_address) do
      cidrs when is_binary(cidrs) and cidrs != "" -> ["-O", "source-address=#{cidrs}"]
      _ -> []
    end
  end
end

defmodule OpsCenterWeb.Api.InternalControllerSshCertTest do
  @moduledoc """
  B-2829 (H9-P2): the ssh-cert minting endpoint.

  The certificate is the credential an agent session holds to reach hosts as
  `ops-agent` (NOPASSWD sudo). The contract being pinned:

    * principal is ALWAYS `ops-agent` — the endpoint can never mint a cert
      for root or a human account;
    * validity is bounded (default 1h, hard cap 4h) — the credential a leaked
      environment carries dies at expiry;
    * garbage pubkeys / identities / TTLs are 400s, not sign attempts;
    * no CA configured → 503 fail-closed, never an unsigned anything.
  """

  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.CapabilityGrants

  @token "test-internal-token"
  @tmp_base "/tmp/b2829-test-ca"

  setup do
    prev_token = Application.get_env(:ops_center, :internal_api_token)
    prev_ca = Application.get_env(:ops_center, :fleet_ssh_user_ca)

    ca_dir = Path.join(@tmp_base, "ca-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(ca_dir)

    {_, 0} =
      System.cmd(
        "ssh-keygen",
        ["-t", "ed25519", "-f", Path.join(ca_dir, "user_ca"), "-N", "", "-q"],
        stderr_to_stdout: true
      )

    ca_key = File.read!(Path.join(ca_dir, "user_ca"))
    Application.put_env(:ops_center, :internal_api_token, @token)
    Application.put_env(:ops_center, :fleet_ssh_user_ca, ca_key)

    on_exit(fn ->
      if is_nil(prev_token),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev_token)

      if is_nil(prev_ca),
        do: Application.delete_env(:ops_center, :fleet_ssh_user_ca),
        else: Application.put_env(:ops_center, :fleet_ssh_user_ca, prev_ca)

      File.rm_rf(@tmp_base)
    end)

    :ok
  end

  # B-1452: only an :ssh_cert_minter grant may mint. The shared bearer every
  # tenant VM holds is refused (see the "auth" describe block below).
  defp authed(conn, grant_type \\ :ssh_cert_minter, caps \\ [:mint_ssh_cert]) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(grant_type,
        subject: "coding_agent/ssh_cert",
        slug: "coding_agent",
        capabilities: caps
      )

    bearer(conn, token)
  end

  defp bearer(conn, token) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
  end

  defp mint(conn, params) do
    conn |> authed() |> post("/api/internal/ssh-cert", params)
  end

  # Generates a unique keypair; returns {pub, key_path}. Fails the test with
  # ssh-keygen's own stderr if generation fails (paths are unique per call, so
  # a failure here is a real one, not a stale-file overwrite prompt).
  defp agent_keypair(dir) do
    id = :erlang.unique_integer([:positive])
    key_path = Path.join(dir, "agent-#{id}")

    {out, code} =
      System.cmd("ssh-keygen", ["-t", "ed25519", "-f", key_path, "-N", "", "-q"], stderr_to_stdout: true)

    if code != 0 do
      flunk("ssh-keygen failed (#{code}): #{out}")
    end

    {File.read!(key_path <> ".pub"), key_path}
  end

  describe "auth (B-1452)" do
    test "the shared INTERNAL_API_TOKEN every tenant VM holds is refused", %{conn: conn} do
      {pub, _} = agent_keypair(@tmp_base)

      log =
        capture_log(fn ->
          conn = conn |> bearer(@token) |> post("/api/internal/ssh-cert", %{"pubkey" => pub})
          assert %{"error" => "forbidden"} = json_response(conn, 403)
        end)

      assert log =~ "shared-bearer"
      refute log =~ @token
    end

    test "a grant of another type is refused", %{conn: conn} do
      {pub, _} = agent_keypair(@tmp_base)

      capture_log(fn ->
        conn =
          conn
          |> authed(:gate_runner, [:record_step_timings, :mint_ssh_cert])
          |> post("/api/internal/ssh-cert", %{"pubkey" => pub})

        assert json_response(conn, 403)
      end)
    end

    test "an ssh_cert_minter grant without :mint_ssh_cert is refused", %{conn: conn} do
      {pub, _} = agent_keypair(@tmp_base)

      capture_log(fn ->
        conn =
          conn
          |> authed(:ssh_cert_minter, [:something_else])
          |> post("/api/internal/ssh-cert", %{"pubkey" => pub})

        assert json_response(conn, 403)
      end)
    end

    test "a wrong bearer is 401", %{conn: conn} do
      conn = conn |> bearer("nope") |> post("/api/internal/ssh-cert", %{"pubkey" => "x"})
      assert json_response(conn, 401)
    end
  end

  test "mints an ops-agent cert that ssh-keygen -L validates" do
    {pub, priv_path} = agent_keypair(@tmp_base)

    conn = mint(build_conn(), %{"pubkey" => pub, "identity" => "run-123"})
    assert %{"cert" => cert} = json_response(conn, 200)
    # The body is base64 — the principal lives inside it; ssh-keygen -L below
    # is the readable assertion.
    assert cert =~ "ssh-ed25519-cert"

    # The cert must sit next to the private key under its standard name for
    # `ssh -i` to pick it up automatically.
    cert_path = priv_path <> "-cert.pub"
    File.write!(cert_path, cert)

    {out, 0} = System.cmd("ssh-keygen", ["-L", "-f", cert_path])
    assert out =~ "Type: ssh-ed25519-cert"
    assert out =~ ~s(Key ID: "run-123")
    # The principal is the WHOLE security boundary — root/humans unreachable.
    assert Regex.match?(~r/Principals:.*ops-agent/s, out)
    # Bounded validity — the whole point of the channel.
    assert out =~ "Valid: from"
  end

  test "an oversized TTL is a 400, not a sign attempt" do
    {pub, _} = agent_keypair(@tmp_base)

    conn = mint(build_conn(), %{"pubkey" => pub, "ttl_seconds" => 86_400 * 7})
    assert %{"error" => msg} = json_response(conn, 400)
    assert msg =~ "4h"
  end

  test "garbage pubkey is a 400" do
    conn = mint(build_conn(), %{"pubkey" => "definitely not a key"})
    assert json_response(conn, 400)
  end

  test "missing pubkey is a 400" do
    conn = mint(build_conn(), %{})
    assert %{"error" => error} = json_response(conn, 400)
    assert error =~ "pubkey"
  end

  test "an identity with control characters is a 400" do
    {pub, _} = agent_keypair(@tmp_base)

    conn = mint(build_conn(), %{"pubkey" => pub, "identity" => "bad\nidentity"})
    assert json_response(conn, 400)
  end

  test "no CA configured fails closed with 503" do
    Application.delete_env(:ops_center, :fleet_ssh_user_ca)
    {pub, _} = agent_keypair(@tmp_base)

    log =
      capture_log(fn ->
        conn = mint(build_conn(), %{"pubkey" => pub})
        assert %{"error" => error} = json_response(conn, 503)
        assert error =~ "FLEET_SSH_USER_CA"
      end)

    assert log =~ "failing closed"
  end
end

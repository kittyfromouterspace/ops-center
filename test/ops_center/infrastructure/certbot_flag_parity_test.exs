defmodule OpsCenter.Infrastructure.CertbotFlagParityTest do
  @moduledoc """
  B-1495 — the certbot invocation is stated in THREE places and all three must
  agree:

    1. `infrastructure/roles/haproxy/tasks/main.yml` — the play-time issuance
       loop (B-1000), which issues every inventory-declared domain.
    2. `infrastructure/roles/fusebox/templates/sudoers.j2` — the NOPASSWD grant.
       sudo matches the command by its literal argv prefix, so a flag that
       drifts here does not warn, it DENIES: `sudo: a password is required`.
    3. `Fusebox.Certbot.issue_args/3` in the fusebox repo — what actually runs.

  Drift between (1) and (3) is worse than a denial, because it succeeds: certbot
  copies the flags it was invoked with into `renewal/<domain>.conf`, so a cert
  issued with different flags issues once and then renews differently — or stops
  renewing — on a cron nobody is watching. `example.org` already served an expired
  fallback cert for six weeks that way (B-1000).

  Same fencing logic as `OpsCenter.Security.VendorArtifactsTest`: parse the real
  files, fail the build when a restated claim diverges.
  """
  use ExUnit.Case, async: true

  @infra Path.expand("../../../infrastructure", __DIR__)

  # What `Fusebox.Certbot.issue_args/3` renders, with the two site-specific
  # values and the domain held as placeholders. Pinned identically by
  # `Fusebox.CertbotTest."renders the canonical flag sequence"` in the fusebox
  # repo — that test owns the literal, this one owns the agreement.
  @canonical "certbot certonly --standalone --http-01-port VAR --non-interactive " <>
               "--agree-tos --keep-until-expiring --key-type ecdsa --email VAR " <>
               "--deploy-hook /usr/local/bin/certbot-haproxy-deploy -d DOMAIN"

  test "the Ansible issuance task uses the canonical flag sequence" do
    assert normalize(ansible_certbot_command()) == @canonical
  end

  test "the fusebox sudoers grant permits exactly that command" do
    assert normalize(sudoers_certbot_grant()) == @canonical
  end

  test "the sudoers grant also covers the takedown path" do
    # `Fusebox.Certbot.revoke/1` runs this; without the grant a takedown leaves
    # the lineage behind and the next renewal re-publishes a cert for a name we
    # no longer host.
    assert normalize(sudoers_delete_grant()) ==
             "certbot delete --cert-name DOMAIN --non-interactive"
  end

  # ── Reading the real files ────────────────────────────────────────────

  # The task's `cmd:` is a YAML folded scalar (`>-`), so the command is every
  # indented line until the next key at the task's own indentation.
  defp ansible_certbot_command do
    @infra
    |> Path.join("roles/haproxy/tasks/main.yml")
    |> File.read!()
    |> String.split("\n")
    |> Enum.drop_while(&(not String.contains?(&1, "certbot certonly --standalone")))
    |> Enum.take_while(&(String.starts_with?(&1, "      ") or String.contains?(&1, "certbot certonly")))
    |> Enum.join(" ")
  end

  defp sudoers_certbot_grant do
    sudoers_line("certbot certonly")
  end

  defp sudoers_delete_grant do
    sudoers_line("certbot delete")
  end

  defp sudoers_line(needle) do
    @infra
    |> Path.join("roles/fusebox/templates/sudoers.j2")
    |> File.read!()
    |> String.split("\n")
    |> Enum.find(fn line ->
      String.starts_with?(line, "fusebox ALL=(root)") and String.contains?(line, needle)
    end)
    |> case do
      nil -> flunk("no sudoers grant for `#{needle}` in roles/fusebox/templates/sudoers.j2")
      line -> line
    end
  end

  # Collapse the three dialects onto one comparable string: drop the sudoers
  # preamble and absolute path, fold Jinja expressions (`{{ x | default(y) }}`)
  # and the sudo wildcard to placeholders, squeeze whitespace.
  defp normalize(raw) do
    raw
    |> String.replace(~r/fusebox ALL=\(root\) NOPASSWD:\s*/, "")
    |> String.replace(~r/\{\{[^}]*\}\}/, "VAR")
    |> String.replace("/usr/bin/certbot", "certbot")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.replace(~r/(-d|--cert-name) (VAR|\*)(\s|$)/, "\\1 DOMAIN\\3")
  end
end

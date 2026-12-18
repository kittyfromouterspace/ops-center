defmodule OpsCenter.Monitoring.Rules.GuestPathOpen do
  @moduledoc """
  Pages when the internal path canary (B-2723, H11 step 3) finds a
  should-be-CLOSED guest-isolation path succeeding.

  Every firecracker host runs `guest-path-canary.timer` (every 5 min), which
  drives the negative-path probes THROUGH its local unmarked guest
  (`fusebox-ctl ssh`) — the exact vantage an attacker would have:

    * H2 local: guest → own host's Fusebox dist ports (b2714 drop)
    * H2 mesh:  guest → a peer host's dist over WireGuard (b2714 drop on the
      source host)
    * H3 L2:    guest → another project's VM on the same bridge (b2715 drop)
    * H1a UDP:  guest → a peer's VXLAN underlay, judged on the host-side
      b2712 drop-counter delta (delta 0 while the packet was sent = leaked)

  Any success is a firewall regression on the guest-isolation contract and
  pages. This is the permanent regression signal for the H1a/H2/H3 fixes —
  the same paths whose closure they shipped.

  Events arrive out-of-band via `/api/internal/security/events` →
  `Security.EventHandler` (rule name `guest_path_open` → this module).

  Same lifetime reasoning as `UnexpectedPublicPort` and `VmSandboxRegression`:
  the registry default resolves a state's page on the next tick, so a leaked
  path would produce a 3-second page. This module is deliberately NOT
  registered in the Registry and declares a TTL of 1 hour (≈ 12 canary
  cycles): the alert stays open while the path stays open and ages out ~1 h
  after the path closes again.

  H1b (masquerade) paths are deliberately not probed until B-2713 ships —
  the masquerade is still fleet posture, so those paths are legitimately
  open and probing them would false-page.
  """

  use OpsCenter.Monitoring.Rule

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Security tier: a guest-isolation path is open — cross-project or guest→host-root reach is possible again."
    }

  @impl true
  def event_ttl_ms, do: to_timeout(hour: 1)

  @impl true
  def runbook_path, do: "guest-path-open.md"

  @impl true
  def route, do: :page

  @impl true
  def remediation_hint do
    "Identify what changed on the named host's nftables (`nft list ruleset`, " <>
      "diff against the repo template) — the b2712/b2714/b2715 rules must sit " <>
      "BEFORE the broad accepts. A ruleset reload from an old template or a " <>
      "hand edit is the usual cause; re-apply via Ansible " <>
      "(`site.yml -t nftables -l <host>`). If a rule was reordered by a deploy, " <>
      "that is a template bug — ticket it against B-1459."
  end

  @impl true
  def evaluate do
    []
  end
end

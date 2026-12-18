defmodule OpsCenter.Monitoring.Rules.UnexpectedPublicPort do
  @moduledoc """
  Pages when the external port scan (B-2723, H11 step 2) finds a TCP port open
  on a fleet host's public/floating IP that is not in that host's allowlist.

  The scanner runs on the db voter witness (`roles/external_monitor`,
  `external-portscan.timer`, every 6 h) and POSTs critical security events to
  `/api/internal/security/events`; `Security.EventHandler` maps the event's
  `rule` name to THIS module, so the finding arrives out-of-band via
  `AlertManager.submit_findings/1` (sub-second page delivery).

  ## Why a dedicated rule instead of the `HostCriticalEvent` default

  The first live run proved the default wrong for this signal:
  `HostCriticalEvent` is registered in `Monitoring.Registry`, so the dispatch
  sweep resolves its alerts on the next tick (its `evaluate/0` returns `[]`) —
  a port that stays open produced a 3-second page and an instantly-green board.
  An open port is a STATE, not an instant: the alert must outlive the tick.

  This module is therefore deliberately NOT registered in the Registry
  (event-sourced, like `HostSecurityWarning` — see that module's doc for the
  same reasoning), and declares an `event_ttl_ms` LONGER than the scan cadence:
  every clean cycle re-posts nothing, so the alert stays open while the port
  stays open (each new event within the window refreshes it) and ages out
  ~25 h after the port actually closes.

  ## Shadow graduation

  No `shadow_until/0`: the signal is a deterministic allowlist diff (not a
  heuristic), and the delivery path was validated live on 2026-11-15 — three
  pages fired through the `HostCriticalEvent` default during the first-run
  debugging (including the deliberate acceptance test on a compute host :8080, which
  paged and resolved as designed). Skipping shadow would mute a proven signal
  for a week, not protect it.

  Deliberate blind spot: UDP is not scanned (open|filtered ambiguity), so a
  rogue UDP listener is invisible here. WireGuard mesh reachability is covered
  by the mesh rules; the HTTP edge by the probe rules.
  """

  use OpsCenter.Monitoring.Rule

  @scan_cadence_hours 6

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "Security tier: close the port or widen the allowlist deliberately."}

  # One scan cycle is 6 h; a full TTL window past the last event means the port
  # was absent from at least one full cycle before the alert ages out.
  @impl true
  def event_ttl_ms, do: to_timeout(hour: @scan_cadence_hours * 4 + 1)

  @impl true
  def runbook_path, do: "public-exposure.md"

  @impl true
  def route, do: :page

  @impl true
  def remediation_hint do
    "Identify the listener on the named host (`ss -tlnp`), decide whether it " <>
      "belongs on the public internet. If accidental: stop it and find what " <>
      "bound it (a deploy, a stray daemon). If legitimate: add it to the " <>
      "host's `external_portscan_allowed_tcp_ports` in the inventory with a " <>
      "reason, and confirm the nft input chain actually limits it. Never " <>
      "silence the scanner instead."
  end

  @impl true
  def evaluate do
    []
  end
end

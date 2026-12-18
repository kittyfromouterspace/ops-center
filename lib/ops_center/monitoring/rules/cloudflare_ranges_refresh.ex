defmodule OpsCenter.Monitoring.Rules.CloudflareRangesRefresh do
  @moduledoc """
  B-2203: **HAProxy's Cloudflare edge list changed, or could not be kept
  current.**

  Raised only by `OpsCenter.Jobs.CloudflareRangesRefresh`, never by the
  monitoring tick. Scopes:

    * `cloudflare_ranges/<server>`: a change was applied on that host (info), or
      the guard refused one, or a step failed (warning);
    * `cloudflare_ranges/upstream`: the published list was unreachable or
      failed validation;
    * `cloudflare_ranges/coverage`: no connected HAProxy has the list loaded.

  ## Why an event TTL

  An applied change is an instant: it should be seen once and then go away.
  A refusal or failure is a condition, but the job re-raises it on every run
  (every 6 h), so a 13 h TTL keeps it open while it persists and lets it age
  out quietly once a run succeeds. That needs no resolve logic in the job, and
  this rule stays out of `Monitoring.Registry` like `HostSecurityWarning`, so
  the dispatch sweep never resolves it by absence.
  """

  use OpsCenter.Monitoring.Rule

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "A refused removal needs a human to confirm it against cloudflare.com/ips."}

  @impl true
  def runbook_path, do: "cloudflare-ranges-refresh.md"

  @impl true
  def route, do: :notify

  @impl true
  def event_ttl_ms, do: to_timeout(hour: 13)

  @impl true
  def remediation_hint do
    "An info alert is a record of an applied change: nothing to do. A refusal means " <>
      "Cloudflare's list would remove more ranges than one run may; check " <>
      "https://www.cloudflare.com/ips/ and apply by hand (runbook). A failure names the " <>
      "host step that failed; the next run retries it."
  end

  @impl true
  def evaluate, do: []
end

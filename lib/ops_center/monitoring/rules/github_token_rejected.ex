defmodule OpsCenter.Monitoring.Rules.GithubTokenRejected do
  @moduledoc """
  B-41: **GitHub refused the stored GitHub token.**

  Raised by `OpsCenter.ReleaseChannel.TagSource.GitHub` when a request sent
  with the stored token (service `github`, key `access_token`) answers 401. The
  release channel then lists tags without the token (the platform repos are
  public), so releases keep arriving, but anything else that relies on the
  token is failing too until GitHub is reconnected.

  Scope `github/access_token`. Event rule like `CloudflareRangesRefresh`: it is
  re-raised on every release check (every 10 minutes) while the token stays
  bad, and the 1 h TTL lets it age out once the token works again. It stays
  out of `Monitoring.Registry`, so the dispatch sweep never resolves it by
  absence.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "Reconnect GitHub in OpsCenter; only the owner can authorise it."}

  @impl true
  def runbook_path, do: "github-token-rejected.md"

  @impl true
  def route, do: :notify

  @impl true
  def event_ttl_ms, do: to_timeout(hour: 1)

  @impl true
  def remediation_hint do
    "Reconnect GitHub in OpsCenter. Release discovery keeps working without the token, " <>
      "at GitHub's anonymous rate limit; other GitHub features fail until it is reconnected."
  end

  @impl true
  def evaluate, do: []

  @doc "The finding for a refused token. Never carries the token."
  @spec finding(pos_integer()) :: Finding.t()
  def finding(status) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "github/access_token",
      severity: :warning,
      message:
        "GitHub refused the stored GitHub token (HTTP #{status}). The release channel " <>
          "now checks tags without it; reconnect GitHub in OpsCenter.",
      metadata: %{"status" => status, "source" => "release_channel"}
    }
  end
end

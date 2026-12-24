defmodule OpsCenter.Monitoring.Rules.GithubTokenRejected do
  @moduledoc """
  B-41: **GitHub refused the stored GitHub token.**

  Raised through `OpsCenter.Infrastructure.GitHubToken.rejected/2` (B-5293)
  when GitHub answers 401 to a request made with OpsCenter's GitHub
  credential: the release channel (which then lists tags without it, B-41),
  the head poller, the provisioner, the Settings check, or a failed
  installation-token mint. Everything that relies on the credential fails
  until GitHub is reconnected.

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

  @doc """
  The finding for a refused token. Never carries the token. `source` is the
  caller that saw the refusal (B-5293: release channel, head poller,
  provisioner, settings, token mint); `mode` is how OpsCenter reaches GitHub
  (`:app` or `:oauth`).
  """
  @spec finding(pos_integer() | nil, keyword()) :: Finding.t()
  def finding(status, opts \\ []) do
    source = opts |> Keyword.get(:source, :release_channel) |> to_string()
    mode = Keyword.get(opts, :mode)

    %Finding{
      rule_module: __MODULE__,
      scope_key: "github/access_token",
      severity: :warning,
      message:
        "GitHub refused OpsCenter's GitHub credential (HTTP #{status || "n/a"}, seen by #{source}); " <>
          "reconnect GitHub in OpsCenter (Settings → GitHub).",
      metadata:
        then(
          %{"status" => status, "source" => source},
          &if(mode, do: Map.put(&1, "mode", to_string(mode)), else: &1)
        )
    }
  end
end

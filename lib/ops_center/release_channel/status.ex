defmodule OpsCenter.ReleaseChannel.Status do
  @moduledoc """
  B-4874: what `release_channel_status` shows: the channel settings, the
  fingerprints of the keys this installation trusts (never the keys' use as
  anything else), the last check, and the last five releases with their
  events. Read-only.
  """

  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.ReleaseChannel.Signers

  require Ash.Query

  @spec render() :: String.t()
  def render, do: Jason.encode!(data(), pretty: true)

  @spec data() :: map()
  def data do
    ch = ReleaseChannel.get()

    signers =
      case Signers.parse(ch.allowed_signers) do
        {:ok, list} -> Enum.map(list, &Map.take(&1, [:principal, :fingerprint]))
        _ -> []
      end

    %{
      channel: ch.channel,
      mode: ch.mode,
      window: %{
        days: ch.window_days,
        start_hour_utc: ch.window_start_hour,
        end_hour_utc: ch.window_end_hour
      },
      paused_at: ch.paused_at,
      paused_reason: ch.paused_reason,
      signers: signers,
      last_checked_at: ch.last_checked_at,
      last_error: ch.last_error,
      releases: Enum.map(recent(), &release/1)
    }
  end

  defp recent do
    ReleaseCandidate
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(5)
    |> Ash.read!(authorize?: false)
  end

  defp release(c) do
    %{
      version: c.version,
      state: c.state,
      breaking_migrations: c.breaking_migrations,
      error: c.error,
      artifacts: Map.new(c.artifacts, fn {k, v} -> {k, String.slice(v || "", 0, 12)} end),
      steps: c.steps,
      approval_proposal_id: c.approval_proposal_id,
      events: Enum.take(c.events, -10)
    }
  end
end

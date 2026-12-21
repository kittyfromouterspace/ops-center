defmodule OpsCenter.ReleaseChannel.Poller do
  @moduledoc """
  B-4874: looks for a new signed platform release and records it as a
  `ReleaseCandidate`. Nothing is built or applied here; `Rollout` does that.

  A release is a version tag present on every platform repo (lockstep), newer
  than the tag the `ops_center` project tracks, and allowed by the channel
  (`:stable`: vX.Y.Z; `:candidate`: also -rc.N). An off or paused channel, or
  one without signers, looks for nothing.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.ReleaseChannel.Signers
  alias OpsCenter.ReleaseChannel.TagSource
  alias OpsCenter.ReleaseChannel.Versions

  require Ash.Query
  require Logger

  @platform ["fusebox", "build_agent", "ops_center"]
  # B-5134: 10 minutes (was an hour). A check is one tag listing per platform
  # repo, so this stays far below GitHub's unauthenticated rate limit.
  @interval_s 600

  @doc "The platform projects, in rollout order."
  def platform, do: @platform

  @doc "Seconds between automatic checks."
  def interval_s, do: @interval_s

  @doc """
  B-5134: look for a new release now and say what happened: `outcome` is
  `found` (with `version`), `nothing_new`, `off`, `paused`, `rolling_out` or
  `error`; `detail` says why; `next_check_at` is the next automatic check.
  """
  @spec check_now(DateTime.t()) :: map()
  def check_now(now \\ DateTime.utc_now()) do
    channel = ReleaseChannel.get()
    rolling = rolling_out_version()
    before = candidate_versions()

    :ok = check(now)
    checked = ReleaseChannel.get()
    new = Enum.reject(candidate_versions(), &MapSet.member?(before, &1))

    result =
      cond do
        channel.channel == :off ->
          %{outcome: "off", detail: "the release channel is off: nothing is checked"}

        channel.paused_at ->
          %{outcome: "paused", detail: "paused: #{channel.paused_reason}"}

        rolling ->
          %{
            outcome: "rolling_out",
            detail: "#{rolling} is rolling out; newer releases wait until it is done"
          }

        checked.last_error ->
          %{outcome: "error", detail: checked.last_error}

        # a check records at most one release
        new != [] ->
          [version | _] = new
          %{outcome: "found", version: version, detail: "found #{version}"}

        true ->
          %{outcome: "nothing_new", detail: "no newer signed release on every platform repo"}
      end

    Logger.info("ReleaseChannel: check now: #{result.detail}")
    Map.put(result, :next_check_at, DateTime.shift(checked.last_checked_at, second: @interval_s))
  end

  defp candidate_versions do
    ReleaseCandidate
    |> Ash.read!(authorize?: false)
    |> MapSet.new(& &1.version)
  end

  defp rolling_out_version do
    ReleaseCandidate
    |> Ash.Query.filter(state == :rolling_out)
    |> Ash.read!(authorize?: false)
    |> case do
      [c | _] -> c.version
      [] -> nil
    end
  end

  @doc "Check when the last check is older than the poll interval."
  def maybe_check(now \\ DateTime.utc_now()) do
    channel = ReleaseChannel.get()

    if is_nil(channel.last_checked_at) or
         DateTime.diff(now, channel.last_checked_at) >= @interval_s,
       do: check(now),
       else: :ok
  end

  @doc "Look for a new release now. Always `:ok`; problems land on the channel's `last_error`."
  @spec check(DateTime.t()) :: :ok
  def check(now \\ DateTime.utc_now()) do
    channel = ReleaseChannel.get()

    result =
      cond do
        channel.channel == :off ->
          :ok

        channel.paused_at ->
          :ok

        # a newer release waits until the one rolling out has finished
        OpsCenter.ReleaseChannel.Rollout.rolling_out?() ->
          :ok

        match?({:error, _}, Signers.parse(channel.allowed_signers)) ->
          {:error, "no release signers"}

        true ->
          safe_discover(channel, now)
      end

    error =
      case result do
        :ok -> nil
        {:error, reason} -> String.slice(to_string(reason), 0, 500)
      end

    ReleaseChannel.record_check(channel, %{last_error: error}, authorize?: false)
    :ok
  end

  # A raising check must not stop the worker before Rollout.tick runs.
  defp safe_discover(channel, now) do
    discover(channel, now)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp discover(channel, now) do
    with {:ok, projects} <- platform_projects(),
         {:ok, current} <- current_version(projects),
         {:ok, tags} <- list_tags(projects) do
      case Versions.newest(tags, current, channel.channel) do
        nil -> :ok
        {version, _} -> record(version, projects, now)
      end
    end
  end

  defp platform_projects do
    projects =
      Project
      |> Ash.Query.filter(system == true and slug in ^@platform)
      |> Ash.read!(authorize?: false)

    if projects == [],
      do: {:error, "no platform projects registered"},
      else: {:ok, projects}
  end

  defp current_version(projects) do
    case Enum.find(projects, &(&1.slug == "ops_center")) do
      %{branch: branch} when is_binary(branch) -> {:ok, branch}
      _ -> {:error, "the ops_center project tracks no release tag"}
    end
  end

  defp list_tags(projects) do
    Enum.reduce_while(projects, {:ok, %{}}, fn project, {:ok, acc} ->
      case TagSource.impl().list(TagSource.owner_repo(project.repo)) do
        {:ok, tags} ->
          {:cont, {:ok, Map.put(acc, project.slug, tags)}}

        {:error, reason} ->
          {:halt, {:error, "listing tags of #{project.slug}: #{inspect(reason)}"}}
      end
    end)
  end

  defp record(version, projects, now) do
    existing =
      ReleaseCandidate
      |> Ash.Query.filter(version == ^version)
      |> Ash.read_one!(authorize?: false)

    if existing, do: :ok, else: create(version, projects, now)
  end

  defp create(version, projects, now) do
    peeled =
      Enum.reduce_while(projects, {:ok, %{}}, fn project, {:ok, acc} ->
        case TagSource.impl().peel(TagSource.owner_repo(project.repo), version) do
          {:ok, info} ->
            {:cont, {:ok, Map.put(acc, project.slug, info)}}

          {:error, reason} ->
            {:halt, {:error, "reading #{version} of #{project.slug}: #{inspect(reason)}"}}
        end
      end)

    with {:ok, peeled} <- peeled do
      breaking =
        Enum.any?(peeled, fn {_, info} -> Versions.breaking_migrations?(info.message) end)

      {:ok, candidate} =
        ReleaseCandidate.discover(
          %{
            version: version,
            tags: Map.new(peeled, fn {slug, info} -> {slug, info.commit} end),
            breaking_migrations: breaking,
            events: [
              %{
                "at" => DateTime.to_iso8601(now),
                "event" => "discovered",
                "detail" =>
                  "#{version} on #{Enum.map_join(projects, ", ", & &1.slug)}" <>
                    if(breaking, do: " (migrations: breaking)", else: "")
              }
            ]
          },
          authorize?: false
        )

      supersede_older(candidate, now)
      Logger.info("ReleaseChannel: found #{version}")
      :ok
    end
  end

  # An older release that has not started rolling out is replaced by the newer one.
  defp supersede_older(candidate, now) do
    ReleaseCandidate
    |> Ash.Query.filter(id != ^candidate.id and state in [:discovered, :building, :ready, :awaiting_approval])
    |> Ash.read!(authorize?: false)
    |> Enum.each(fn old ->
      ReleaseCandidate.record!(
        old,
        %{
          state: :superseded,
          finished_at: now,
          events:
            old.events ++
              [
                %{
                  "at" => DateTime.to_iso8601(now),
                  "event" => "superseded",
                  "detail" => "by #{candidate.version}"
                }
              ]
        },
        authorize?: false
      )
    end)
  end
end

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
  @interval_s 3600

  @doc "The platform projects, in rollout order."
  def platform, do: @platform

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

defmodule OpsCenter.ReleaseChannel.Versions do
  @moduledoc """
  B-4874: which signed release tag the channel should offer next (pure).

  Release tags are `vMAJOR.MINOR.PATCH`, and `vMAJOR.MINOR.PATCH-rc.N` for
  release candidates. The platform repos are tagged in lockstep, so a version
  counts only once every platform repo has it. Discovery only: whether a tag
  is signed is decided by the builder (`git verify-tag`), never here.
  """

  @tag ~r/\Av(\d+\.\d+\.\d+(?:-rc\.\d+)?)\z/

  @doc """
  The newest version above `current` that every repo in `tags_by_repo`
  (`%{slug => %{tag => commit}}`) carries, and the commit per repo; nil when
  there is none.
  """
  @spec newest(%{String.t() => %{String.t() => String.t()}}, String.t() | nil, atom()) ::
          {String.t(), %{String.t() => String.t()}} | nil
  def newest(tags_by_repo, _current, _channel) when map_size(tags_by_repo) == 0, do: nil

  def newest(tags_by_repo, current, channel) when channel in [:stable, :candidate] do
    case parse(current) do
      {:ok, current} ->
        tags_by_repo
        |> Map.values()
        |> Enum.map(fn tags -> tags |> Map.keys() |> MapSet.new() end)
        |> Enum.reduce(&MapSet.intersection/2)
        |> Enum.filter(fn tag ->
          case parse(tag) do
            {:ok, v} -> offered?(v, channel) and Version.compare(v, current) == :gt
            :error -> false
          end
        end)
        |> Enum.max(&(compare(&1, &2) != :lt), fn -> nil end)
        |> case do
          nil ->
            nil

          tag ->
            {tag, Map.new(tags_by_repo, fn {slug, tags} -> {slug, Map.fetch!(tags, tag)} end)}
        end

      _ ->
        nil
    end
  end

  def newest(_tags, _current, _channel), do: nil

  @doc "Compare two release tags."
  @spec compare(String.t(), String.t()) :: :gt | :eq | :lt
  def compare(a, b) do
    {:ok, va} = parse(a)
    {:ok, vb} = parse(b)
    Version.compare(va, vb)
  end

  @doc "Parse a release tag (`v1.2.3`, `v1.2.3-rc.1`)."
  @spec parse(term()) :: {:ok, Version.t()} | :error
  def parse(tag) when is_binary(tag) do
    case Regex.run(@tag, tag) do
      [_, v] -> Version.parse(v)
      _ -> :error
    end
  end

  def parse(_), do: :error

  @doc "Does the tag message declare migrations that an older release cannot run against?"
  @spec breaking_migrations?(String.t() | nil) :: boolean()
  def breaking_migrations?(message) when is_binary(message), do: message =~ ~r/^\s*migrations:\s*breaking\s*$/im

  def breaking_migrations?(_), do: false

  defp offered?(%Version{pre: []}, _channel), do: true
  defp offered?(%Version{pre: ["rc", n]}, :candidate) when is_integer(n), do: true
  defp offered?(_, _), do: false
end

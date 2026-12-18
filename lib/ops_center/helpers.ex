defmodule OpsCenter.Helpers do
  @moduledoc """
  Shared helpers for backend modules.
  """

  def timestamp_version do
    Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
  end

  @doc """
  Normalize a repo reference into a full Git URL.

  Accepts `"owner/repo"` shorthand, `"git@..."`, or `"https://..."` URLs.
  """
  def normalize_repo_url(nil), do: nil

  def normalize_repo_url(repo, slug \\ nil) do
    host = if slug, do: "github-#{slug}", else: "github.com"

    cond do
      String.starts_with?(repo, "git@") -> repo
      String.starts_with?(repo, "https://") -> repo
      true -> "git@#{host}:#{repo}.git"
    end
  end

  @doc """
  Derives the Elixir release module name from a project slug.

  E.g. `"ops_center"` -> `"OpsCenter.Release"`,
       `"third_app"` -> `"ThirdApp.Release"`
  """
  def derive_release_module(project_slug) do
    module_name =
      project_slug
      |> String.split("_")
      |> Enum.map_join(&String.capitalize/1)

    "#{module_name}.Release"
  end
end

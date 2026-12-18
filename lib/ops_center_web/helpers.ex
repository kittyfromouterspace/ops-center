defmodule OpsCenterWeb.Helpers do
  @moduledoc """
  Shared formatting helpers for LiveViews.
  """

  def format_datetime(nil), do: "---"
  def format_datetime(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  def format_bytes(nil), do: "---"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1024, do: "#{Float.round(bytes / 1024, 1)} KB"

  def format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  def format_bytes(_), do: "---"

  def mission_name(nil, _), do: "---"

  def mission_name(project_id, projects_by_id) do
    case Map.get(projects_by_id, project_id) do
      nil -> "Unknown"
      project -> project.name
    end
  end
end

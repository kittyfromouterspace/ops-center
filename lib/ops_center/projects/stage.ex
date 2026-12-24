defmodule OpsCenter.Projects.Stage do
  @moduledoc """
  B-26 part B: whether a project is a test site, for its TEST banner
  (`OPS_CENTER_STAGE` in the app's env) and the edge's `noindex`.

  Only a project marked `:live`, or a platform project (`system: true`), is
  `"production"`. A `:test` project and one with no environment are
  `"test"`: a forgotten setting then shows a banner on a real site, which
  someone notices, instead of a test site passing for the real one (owner
  decision 2026-12-24). Mark a real site live with `set_project_environment`.
  """

  @type stage :: String.t()

  @spec of(map()) :: stage()
  def of(project), do: if(production?(project), do: "production", else: "test")

  @doc """
  The stage as Ops Center shows it next to a project's name: "LIVE",
  "TEST", "TEST · UNMARKED" (no environment set, so a test site) or
  "PLATFORM".
  """
  @spec label(map()) :: String.t()
  def label(%{system: true}), do: "PLATFORM"
  def label(%{environment: :live}), do: "LIVE"
  def label(%{environment: :test}), do: "TEST"
  def label(_), do: "TEST · UNMARKED"

  @spec production?(map()) :: boolean()
  def production?(%{system: true}), do: true
  def production?(%{environment: :live}), do: true
  def production?(_), do: false
end

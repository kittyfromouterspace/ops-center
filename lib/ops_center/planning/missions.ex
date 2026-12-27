defmodule OpsCenter.Planning.Missions do
  @moduledoc """
  The missions a ticket is filed under (B-5431).

  A ticket with no mission is readable by every signed-in user and key, so a
  new ticket names at least one (`Validations.RequireMission`). A caller
  inside the control plane, with no person choosing, files under the
  platform's own mission: the `ops_center` system project, which only
  platform admins and backlog staff read. Where an install has no such
  project, those tickets are filed with no mission as before (`filing_opts/1`).
  """

  alias OpsCenter.Domain.Project

  require Ash.Query
  require Logger

  @platform_slug "ops_center"

  @doc "The slugs as given, trimmed, without blanks and repeats."
  @spec clean(term()) :: [String.t()]
  def clean(slugs) when is_list(slugs) do
    slugs
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def clean(_slugs), do: []

  @doc "Those of `slugs` that name a mission."
  @spec existing([String.t()]) :: [String.t()]
  def existing([]), do: []

  def existing(slugs) do
    # authz: answers only whether a slug the caller gave names a mission.
    Project
    |> Ash.Query.filter(slug in ^slugs)
    |> Ash.Query.select([:slug])
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.slug)
  end

  @doc "The platform's own mission as a slug list; empty when the install has none."
  @spec platform() :: [String.t()]
  def platform do
    # authz: a fixed lookup of the platform project, no caller input.
    if Project
       |> Ash.Query.filter(slug == @platform_slug and system == true)
       |> Ash.exists?(authorize?: false),
       do: [@platform_slug],
       else: []
  end

  @doc """
  The missions for a ticket the control plane files itself: the slugs the
  caller named, or the platform mission. Empty means the filing has no
  mission and will be refused.
  """
  @spec for_filing(term()) :: [String.t()]
  def for_filing(slugs) do
    case clean(slugs) do
      [] -> platform()
      named -> named
    end
  end

  @doc """
  The create options for a ticket the control plane files itself with
  `slugs` from `for_filing/1`. With no mission at all (nothing named, and an
  install without the platform mission) the ticket is still filed, with no
  mission, and a warning is logged: an agent finding or an incident follow-up
  must not be lost over this. Only code inside the control plane can pass
  this context; no MCP tool or form does.
  """
  @spec filing_opts([String.t()]) :: keyword()
  def filing_opts([]) do
    Logger.warning(
      "Planning.Missions: filing a ticket with no mission (no ops_center platform project); every signed-in user can read it"
    )

    [context: %{system_filing: true}]
  end

  def filing_opts(_slugs), do: []
end

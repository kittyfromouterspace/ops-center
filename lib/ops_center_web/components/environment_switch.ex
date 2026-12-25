defmodule OpsCenterWeb.Components.EnvironmentSwitch do
  @moduledoc """
  B-5260: the TEST | LIVE switch on the mission page (B-5259 design).

  Each environment keeps its own mission page (its own slug), so every tab
  shows the selected side. The switch links the two pages and shows both
  sides at a glance: version, healthy replicas, and whether live runs an
  older build than test. A side the viewer can't open shows "no access" and
  nothing else.
  """
  use Phoenix.Component

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Environments

  require Ash.Query

  @doc """
  The switch's data for `project`, or nil when it isn't part of a pair.
  `can_open?` decides, per project id, whether the viewer may open that page.
  With `manage?` (a fleet operator, B-5261) a missing side links to the
  go-live / add-test wizard.
  """
  @spec build(map(), (String.t() -> boolean()), boolean()) :: map() | nil
  def build(project, can_open?, manage? \\ false) do
    case Environments.pair(project.slug) do
      {:ok, %{single: nil, test: test, live: live}} ->
        setup = if manage?, do: setup_path(project)

        sides = %{
          test: side(test, project, can_open?, setup),
          live: side(live, project, can_open?, setup)
        }

        sides |> Map.put(:live_behind?, behind?(sides)) |> Map.put(:setup, setup)

      _ ->
        nil
    end
  end

  @doc "The environments page (wizard or readiness) of a project."
  def setup_path(project), do: "/missions/#{project.slug}/environments"

  defp side(nil, _current, _can_open?, setup), do: %{state: :missing, setup: setup}
  defp side(p, current, can_open?, _setup), do: side(p, current, can_open?)

  defp side(p, current, can_open?) do
    cond do
      p.id == current.id -> Map.merge(%{state: :current, slug: p.slug}, status(p))
      can_open?.(p.id) -> Map.merge(%{state: :other, slug: p.slug}, status(p))
      true -> %{state: :no_access}
    end
  end

  defp status(project) do
    # authz: the viewer can open this project (can_open? checked in side/3).
    project = Ash.load!(project, :live_replica_count, authorize?: false)

    query = Ash.Query.filter(ProjectIntent, project_id == ^project.id)

    # authz: same project as above, already access-checked.
    version =
      case Ash.read_one(query, authorize?: false) do
        {:ok, %{desired_version: v}} when is_binary(v) -> v
        _ -> nil
      end

    %{version: version, healthy: project.live_replica_count || 0}
  end

  defp behind?(%{test: %{version: t}, live: %{version: l}}) when is_binary(t) and is_binary(l), do: t != l

  defp behind?(_), do: false

  attr :switch, :map, required: true
  # B-64: the open tab; the other side's link keeps it, so switching on LOGS
  # shows the other member's logs.
  attr :tab, :atom, default: :overview

  def environment_switch(assigns) do
    ~H"""
    <nav
      data-env-switch
      aria-label="Environment"
      class="mb-4 flex flex-wrap items-stretch gap-2 font-mono text-xs tracking-wider"
    >
      <.env_side env={:live} side={@switch.live} tab={@tab} />
      <.env_side env={:test} side={@switch.test} tab={@tab} />
      <.link
        :if={@switch.live_behind? and is_binary(@switch[:setup])}
        navigate={@switch[:setup]}
        data-env-behind
        class="self-center rounded border border-warning/40 px-2 py-1 text-warning hover:border-warning"
      >
        LIVE IS BEHIND TEST · PROMOTE →
      </.link>
      <span
        :if={@switch.live_behind? and !is_binary(@switch[:setup])}
        data-env-behind
        class="self-center rounded border border-warning/40 px-2 py-1 text-warning"
      >
        LIVE IS BEHIND TEST
      </span>
    </nav>
    """
  end

  attr :env, :atom, required: true
  attr :side, :map, required: true
  attr :tab, :atom, default: :overview

  defp env_side(%{side: %{state: :current}} = assigns) do
    ~H"""
    <div
      data-env={@env}
      aria-current="page"
      class="rounded border border-primary bg-primary/10 px-3 py-1.5 text-primary"
    >
      <.env_body env={@env} side={@side} />
    </div>
    """
  end

  defp env_side(%{side: %{state: :other}} = assigns) do
    ~H"""
    <.link
      navigate={side_path(@side.slug, @tab)}
      data-env={@env}
      class="rounded border border-base-content/20 px-3 py-1.5 transition-colors hover:border-primary hover:text-primary"
    >
      <.env_body env={@env} side={@side} />
    </.link>
    """
  end

  defp env_side(%{side: %{state: :no_access}} = assigns) do
    ~H"""
    <div
      data-env={@env}
      class="rounded border border-base-content/10 px-3 py-1.5 text-base-content/40"
    >
      {label(@env)} <span class="ml-1">no access</span>
    </div>
    """
  end

  defp env_side(%{side: %{state: :missing, setup: setup}} = assigns) when is_binary(setup) do
    ~H"""
    <.link
      navigate={@side.setup}
      data-env={@env}
      data-env-missing
      class="rounded border border-dashed border-base-content/30 px-3 py-1.5 text-base-content/70 hover:border-primary hover:text-primary"
    >
      {label(@env)}: {missing_label(@env)} →
    </.link>
    """
  end

  defp env_side(%{side: %{state: :missing}} = assigns) do
    ~H"""
    <div
      data-env={@env}
      data-env-missing
      title="A fleet operator can set this up"
      class="rounded border border-dashed border-base-content/20 px-3 py-1.5 text-base-content/50"
    >
      {label(@env)}: {missing_label(@env)}
    </div>
    """
  end

  attr :env, :atom, required: true
  attr :side, :map, required: true

  defp env_body(assigns) do
    ~H"""
    <span class="font-semibold">{label(@env)}</span>
    <span class="ml-2 opacity-70">{short(@side.version)}</span>
    <span class="ml-2 opacity-70">{@side.healthy} up</span>
    """
  end

  @doc "The other side's mission page, on the same tab (none for the overview)."
  @spec side_path(String.t(), atom()) :: String.t()
  def side_path(slug, tab) when tab in [nil, :overview], do: "/missions/#{slug}"
  def side_path(slug, tab), do: "/missions/#{slug}?tab=#{tab}"

  defp label(:live), do: "LIVE"
  defp label(:test), do: "TEST"

  defp missing_label(:live), do: "Go live"
  defp missing_label(:test), do: "Add test environment"

  defp short(nil), do: "no version"
  defp short(hash), do: String.slice(hash, 0, 12)
end

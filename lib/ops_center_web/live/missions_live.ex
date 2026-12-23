defmodule OpsCenterWeb.MissionsLive do
  @moduledoc """
  Every mission, grouped by product family (B-310, moved here from Mission
  Control in B-2495 b). A family is one collapsible row carrying its worst
  member's state; ungrouped missions sit beside it, worst first. The state pill
  is replica truth (`MissionControl.mission_groups/2`), not `projects.status`,
  which B-673 found stale.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [filter_projects: 2]

  alias OpsCenter.MissionControl

  @impl true
  def mount(_params, _session, socket) do
    socket = assign(socket, page_title: "Missions", expanded_groups: MapSet.new())
    {:ok, load(socket)}
  end

  @impl true
  def handle_event("toggle_group", %{"family" => family}, socket) do
    expanded = socket.assigns.expanded_groups

    expanded =
      if MapSet.member?(expanded, family),
        do: MapSet.delete(expanded, family),
        else: MapSet.put(expanded, family)

    {:noreply, assign(socket, :expanded_groups, expanded)}
  end

  defp load(socket) do
    groups =
      MissionControl.mission_groups(socket.assigns.current_user, fn projects ->
        projects |> Enum.reject(& &1.system) |> filter_projects(socket) |> one_row_per_pair()
      end)

    count =
      Enum.reduce(groups, 0, fn
        %{kind: :group, count: n}, acc -> acc + n
        _, acc -> acc + 1
      end)

    assign(socket, mission_groups: groups, mission_count: count, platform: platform(socket))
  end

  # B-5260: a linked test/live pair is one row, the live one (its page has the
  # TEST | LIVE switch). A test project whose live side the viewer can't see
  # keeps its own row.
  defp one_row_per_pair(projects) do
    covered =
      for %{environment: :live, environment_of: of} <- projects,
          is_binary(of),
          into: MapSet.new(),
          do: of

    Enum.reject(projects, &(&1.environment == :test and MapSet.member?(covered, &1.slug)))
  end

  # B-5043: the platform's own projects, listed apart from the tenants' and
  # ungrouped. The read policy returns none to a non-admin.
  defp platform(socket) do
    user = socket.assigns.current_user

    if user.platform_role == :admin do
      user
      |> MissionControl.mission_groups(fn projects ->
        for p <- projects, p.system, do: %{p | mission_group: nil}
      end)
      |> Enum.map(& &1.summary)
    else
      []
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="max-w-5xl mx-auto">
      <div class="flex items-center gap-2 mb-6">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-lg font-bold tracking-wider text-primary uppercase">Missions</h2>
        <span class="flex-1 h-px bg-primary/10"></span>
        <span class="badge badge-sm font-mono">{@mission_count}</span>
      </div>

      <div :if={@mission_groups != []} class="flex flex-col gap-2" id="mission-groups">
        <%= for row <- @mission_groups do %>
          <%= if row.kind == :group do %>
            <% expanded = MapSet.member?(@expanded_groups, row.family) %>
            <button
              type="button"
              phx-click="toggle_group"
              phx-value-family={row.family}
              class="cyber-card p-3 flex items-center justify-between hover:border-primary/40 transition-colors text-left"
            >
              <span class="flex items-center gap-2 min-w-0">
                <span class="text-base-content/50 font-mono w-3">
                  {if expanded, do: "▾", else: "▸"}
                </span>
                <span class="text-sm font-bold text-primary tracking-wider truncate">{row.name}</span>
                <span class="text-xs text-base-content/40 font-mono">({row.count})</span>
              </span>
              <span class={"badge badge-sm " <> pill_class(row.pill)}>{pill_label(row.pill)}</span>
            </button>

            <div :if={expanded} class="pl-6 flex flex-col gap-2">
              <.mission_card :for={s <- row.members} s={s} />
            </div>
          <% else %>
            <.mission_card s={row.summary} />
          <% end %>
        <% end %>
      </div>
      <.empty_state
        :if={@mission_groups == []}
        message="No missions registered"
        icon_name="hero-folder"
      />

      <section :if={@platform != []} id="platform-projects" class="mt-10">
        <div class="flex items-center gap-2 mb-2">
          <span class="text-primary/40 text-xs font-bold">//</span>
          <h2 class="text-lg font-bold tracking-wider text-primary uppercase">Platform</h2>
          <span class="flex-1 h-px bg-primary/10"></span>
        </div>
        <p class="text-xs text-base-content/50 mb-4">
          OpsCenter's own parts. Only admins see them, and they cannot be deleted.
        </p>
        <div class="flex flex-col gap-2">
          <.mission_card :for={s <- @platform} s={s} />
        </div>
      </section>
    </div>
    """
  end

  attr :s, :map, required: true

  defp mission_card(assigns) do
    ~H"""
    <.link
      navigate={"/missions/#{@s.project.slug}"}
      class="cyber-card p-3 flex items-center justify-between hover:border-primary/40 transition-colors"
    >
      <span class="min-w-0">
        <span class="text-sm font-bold text-primary tracking-wider truncate">{@s.project.name}</span>
        <span
          :if={env_badge(@s.project)}
          class="badge badge-xs badge-outline font-mono tracking-wider ml-1"
        >{env_badge(@s.project)}</span>
        <span class="text-xs text-base-content/50 font-mono ml-2">
          {@s.replica_count} replica{if @s.replica_count != 1, do: "s"}
          <span :if={@s.intent && @s.intent.desired_version}>
            · {short_hash(@s.intent.desired_version)}
          </span>
          <span :if={@s.project.repo}>· {@s.project.repo}</span>
        </span>
      </span>
      <span class="flex items-center gap-2 shrink-0">
        <span :if={@s[:pending]} class="text-xs text-base-content/60 hidden md:inline">
          {@s.pending.label}
        </span>
        <%!-- one line: tests and readers match the bare >OK< --%>
        <span
          class={"badge badge-sm " <> pill_class(@s.pill)}
          title={@s[:pending] && @s.pending.label}
        >{pill_label(@s.pill)}</span>
      </span>
    </.link>
    """
  end

  defp env_badge(%{environment: :live, environment_of: of}) when is_binary(of), do: "LIVE + TEST"
  defp env_badge(%{environment: :live}), do: "LIVE"
  defp env_badge(%{environment: :test}), do: "TEST"
  defp env_badge(_), do: nil

  defp pill_class(:ok), do: "badge-success"
  defp pill_class(p) when p in [:drift, :down], do: "badge-error"
  defp pill_class(:warn), do: "badge-warning"
  defp pill_class(:paused), do: "badge-warning badge-outline"
  # B-5112: an update on its way (release step, newer GitHub head, a hold).
  defp pill_class(:updating), do: "badge-info"
  defp pill_class(_), do: "badge-ghost"

  defp pill_label(:no_intent), do: "NO INTENT"
  defp pill_label(:no_replicas), do: "NO REPLICAS"
  defp pill_label(other), do: other |> Atom.to_string() |> String.upcase()

  defp short_hash(s), do: if(is_binary(s), do: String.slice(s, 0, 12), else: "—")
end

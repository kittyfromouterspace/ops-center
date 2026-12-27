defmodule OpsCenterWeb.DatabasesLive do
  @moduledoc """
  Databases, with two tabs (B-5397): Databases (this module) and Backups
  (`DatabasesLive.BackupsTab`, was `/backups`). The tab is `?tab=`.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenterWeb.DatabasesLive.BackupsTab

  @tabs [databases: "Databases", backups: "Backups"]

  # Display order and labels; an engine shows in the filter only when present.
  @engines [
    postgresql: {"PostgreSQL", "badge-primary"},
    mysql: {"MySQL", "badge-info"},
    mariadb: {"MariaDB", "badge-accent"},
    redis: {"Redis", "badge-error"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket), do: OpsCenter.PubSub.Broadcaster.subscribe(:backups)

        databases =
          case SafeRead.read(OpsCenter.Domain.Database, actor: socket.assigns.current_user) do
            {:ok, dbs} -> Enum.sort_by(dbs, &{engine_rank(&1.engine), &1.name})
            _ -> []
          end

        {managed, other} = split_managed(databases)

        {:ok,
         socket
         |> assign(
           page_title: OpsCenterWeb.Nav.title(:databases),
           managed: managed,
           other: other,
           show_other: false,
           engine_filter: "all",
           tab: :databases
         )
         |> assign_listed()}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if Map.has_key?(socket.assigns, :databases) do
      tab = tab_param(params, @tabs)
      socket = assign(socket, :tab, tab)
      {:noreply, if(tab == :backups, do: BackupsTab.load(socket), else: socket)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:backups, _payload}, %{assigns: %{tab: :backups}} = socket), do: {:noreply, BackupsTab.load(socket)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event(event, params, socket) when event in ["trigger-backup", "refresh-backups"],
    do: {:noreply, BackupsTab.handle_event(event, params, socket)}

  # B-5395: the page lists what OpsCenter manages. The monitor records every
  # database on the PostgreSQL cluster (the catalog is the source of truth,
  # docs/manifest.md §1.4), which on a shared or development machine is
  # mostly other people's. Those stay one click away.
  def handle_event("toggle_other", _params, socket) do
    {:noreply, socket |> assign(show_other: !socket.assigns.show_other) |> assign_listed()}
  end

  def handle_event("filter_engine", %{"engine" => engine}, socket) do
    known = ["all" | Enum.map(@engines, fn {e, _} -> Atom.to_string(e) end)]
    {:noreply, assign(socket, engine_filter: if(engine in known, do: engine, else: "all"))}
  end

  defp assign_listed(socket) do
    %{managed: managed, other: other, show_other: show_other} = socket.assigns

    databases =
      if show_other,
        do: Enum.sort_by(managed ++ other, &{engine_rank(&1.engine), &1.name}),
        else: managed

    assign(socket,
      databases: databases,
      engine_counts: Enum.frequencies_by(databases, & &1.engine)
    )
  end

  # Managed: a mission's database, OpsCenter's own, and every row of another
  # engine (MySQL, MariaDB and Redis rows exist only for configured hosts).
  defp split_managed(databases) do
    names = managed_postgres_names()
    Enum.split_with(databases, &(&1.engine != :postgresql or MapSet.member?(names, &1.name)))
  end

  defp managed_postgres_names do
    own = OpsCenter.Repo.config()[:database]

    # authz: database names only, for a page behind require_infrastructure_access
    mission_names =
      case Ash.read(OpsCenter.Domain.Project, authorize?: false) do
        {:ok, projects} -> for %{database_name: name} when is_binary(name) <- projects, do: name
        _ -> []
      end

    MapSet.new([own | mission_names])
  end

  defp engine_rank(engine), do: Enum.find_index(@engines, fn {e, _} -> e == engine end) || 99

  defp engine_label(engine), do: @engines |> Keyword.get(engine, {to_string(engine), nil}) |> elem(0)

  defp engine_class(engine), do: @engines |> Keyword.get(engine, {nil, nil}) |> elem(1)
  defp engines, do: Keyword.keys(@engines)

  defp visible(databases, "all"), do: databases

  defp visible(databases, engine), do: Enum.filter(databases, &(Atom.to_string(&1.engine) == engine))

  defp replication(%{metadata: %{"replication" => "none"}}), do: "single host"
  defp replication(%{metadata: %{"replication" => "broken"}}), do: "BROKEN"
  defp replication(%{replication_lag_seconds: lag}) when is_integer(lag), do: "#{lag}s"
  defp replication(_), do: "---"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :shown, visible(assigns.databases, assigns.engine_filter))

    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:databases)}
      subtitle="PostgreSQL, MySQL, MariaDB and Redis."
    />

    <.page_tabs path="/databases" tabs={tabs()} active={@tab} />

    <BackupsTab.tab
      :if={@tab == :backups}
      backups={@backups}
      stats={@backup_stats}
      can_run={can?(@current_user, :admin)}
    />

    <div :if={@tab == :databases}>
      <div :if={@databases != []} class="flex flex-wrap gap-2 mb-4">
        <button
          type="button"
          phx-click="filter_engine"
          phx-value-engine="all"
          class={["btn btn-xs", (@engine_filter == "all" && "btn-primary") || "btn-ghost"]}
        >
          All ({length(@databases)})
        </button>
        <button
          :for={engine <- engines()}
          :if={Map.get(@engine_counts, engine, 0) > 0}
          type="button"
          phx-click="filter_engine"
          phx-value-engine={engine}
          class={[
            "btn btn-xs",
            (@engine_filter == Atom.to_string(engine) && "btn-primary") || "btn-ghost"
          ]}
        >
          {engine_label(engine)} ({Map.get(@engine_counts, engine, 0)})
        </button>
      </div>

      <div :if={@shown != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <div :for={db <- @shown} id={"db-#{db.id}"} data-engine={db.engine} class="relative">
          <span class={[
            "engine-tag badge badge-xs badge-outline tracking-widest uppercase absolute top-2.5 right-4 z-10",
            engine_class(db.engine)
          ]}>
            {engine_label(db.engine)}
          </span>
          <.dossier_card
            title={db.name}
            subtitle={(db.engine == :redis && "ACL user") || db.owner || "no owner"}
            status={db.status}
            navigate={"/databases/#{db.id}"}
          >
            <:field label="Size">
              {cond do
                db.engine == :redis -> "shared instance"
                db.size_mb -> "#{db.size_mb} MB"
                true -> "---"
              end}
            </:field>
            <:field label="Connections">{db.connection_count || "---"}</:field>
            <:field :if={db.engine != :redis} label="Replication">{replication(db)}</:field>
            <:field :if={db.engine == :redis} label="Instance memory">
              {db.metadata["instance_used_memory"] || "---"}
            </:field>
            <:field label={(db.engine == :postgresql && "Owner") || "Host"}>
              {(db.engine == :postgresql && db.owner) || db.metadata["host"] || "---"}
            </:field>
          </.dossier_card>
        </div>
      </div>
      <div :if={@databases == []} id="databases-empty">
        <.empty_state message="No databases yet." icon_name="hero-circle-stack">
          <:action>
            A mission's database shows here once the mission is provisioned.
            <.link navigate={~p"/missions"} class="link link-primary">Go to Missions</.link>
          </:action>
        </.empty_state>
      </div>

      <div :if={@other != []} class="mt-6 text-center">
        <.button
          type="button"
          id="databases-toggle-other"
          phx-click="toggle_other"
          variant="ghost"
          size="xs"
          title="PostgreSQL databases on the same cluster that belong to no mission"
        >
          {if @show_other,
            do: "Hide other databases",
            else: "Show other databases (#{length(@other)})"}
        </.button>
      </div>
    </div>
    """
  end

  defp tabs, do: @tabs
end

defmodule OpsCenterWeb.DatabasesLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead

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
        databases =
          case SafeRead.read(OpsCenter.Domain.Database, actor: socket.assigns.current_user) do
            {:ok, dbs} -> Enum.sort_by(dbs, &{engine_rank(&1.engine), &1.name})
            _ -> []
          end

        {:ok,
         assign(socket,
           page_title: OpsCenterWeb.Nav.title(:databases),
           databases: databases,
           engine_filter: "all",
           engine_counts: Enum.frequencies_by(databases, & &1.engine)
         )}
    end
  end

  @impl true
  def handle_event("filter_engine", %{"engine" => engine}, socket) do
    known = ["all" | Enum.map(@engines, fn {e, _} -> Atom.to_string(e) end)]
    {:noreply, assign(socket, engine_filter: if(engine in known, do: engine, else: "all"))}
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
    <.empty_state
      :if={@databases == []}
      message="No datastores registered // Initialize persistence layer"
      icon_name="hero-circle-stack"
    />
    """
  end
end

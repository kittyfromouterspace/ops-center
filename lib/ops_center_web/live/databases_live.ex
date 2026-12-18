defmodule OpsCenterWeb.DatabasesLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        databases =
          case SafeRead.read(OpsCenter.Domain.Database, actor: socket.assigns.current_user) do
            {:ok, dbs} -> dbs
            _ -> []
          end

        {:ok, assign(socket, page_title: "Datastores", databases: databases)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Datastores" subtitle="PostgreSQL datastore management // Persistence layer" />

    <div :if={@databases != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={db <- @databases}
        title={db.name}
        subtitle={db.owner || "no owner"}
        status={db.status}
        navigate={"/databases/#{db.id}"}
      >
        <:field label="Size">{(db.size_mb && "#{db.size_mb} MB") || "---"}</:field>
        <:field label="Connections">{db.connection_count || "---"}</:field>
        <:field label="Repl. Lag">
          {(db.replication_lag_seconds && "#{db.replication_lag_seconds}s") || "---"}
        </:field>
        <:field label="Owner">{db.owner || "---"}</:field>
      </.dossier_card>
    </div>
    <.empty_state
      :if={@databases == []}
      message="No datastores registered // Initialize persistence layer"
      icon_name="hero-circle-stack"
    />
    """
  end
end

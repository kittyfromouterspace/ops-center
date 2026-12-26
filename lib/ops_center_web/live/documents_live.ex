defmodule OpsCenterWeb.DocumentsLive do
  @moduledoc """
  Planning documents UI (B-301) — the manual read/edit window over the narrative
  corpus (playbook, operational-knowledge, decisions, runbooks) stored as
  `Planning.Document` rows (B-295). Lists docs with category + text filters; the
  detail view (`DocumentLive`) renders the body and gives admins an edit form
  (which writes a `DocumentRevision`). Non-admins read only — the resource Ash
  policy is the gate; the UI just hides the controls.

  Sibling of `BacklogLive`; same patterns/theme.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Planning.Document

  require Ash.Query

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         socket
         |> assign(page_title: OpsCenterWeb.Nav.title(:documents), category: "", query: "")
         |> load_documents()}
    end
  end

  @impl true
  def handle_event("filter", %{"category" => category}, socket) do
    {:noreply, socket |> assign(:category, category) |> load_documents()}
  end

  def handle_event("search", %{"query" => q} = params, socket) do
    category = Map.get(params, "category", socket.assigns.category)
    {:noreply, socket |> assign(query: q, category: category) |> load_documents()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:documents)}
      subtitle="Plans, decisions and write-ups."
    />

    <div class="flex flex-wrap items-center gap-2 mb-4">
      <button
        :for={cat <- ["", "playbook", "operational-knowledge", "decision", "runbook", "incident"]}
        class={["btn btn-sm", @category == cat && "btn-active", @category != cat && "btn-outline"]}
        phx-click="filter"
        phx-value-category={cat}
      >
        {if cat == "", do: "All", else: cat}
      </button>

      <form id="documents-filter-form" phx-change="search" class="flex gap-2 ml-auto">
        <input
          type="text"
          name="query"
          value={@query}
          placeholder="search title/path/body…"
          phx-debounce="300"
          class="input input-sm input-bordered w-64"
        />
      </form>
    </div>

    <div :if={@documents != []} class="overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr class="text-xs uppercase tracking-wider text-base-content/50">
            <th>Category</th>
            <th>Path</th>
            <th>Title</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={doc <- @documents} class="hover">
            <td><span class="badge badge-xs badge-outline">{doc.category || "—"}</span></td>
            <td>
              <.link navigate={~p"/documents/#{doc.id}"} class="font-mono text-xs text-primary">
                {doc.path}
              </.link>
            </td>
            <td class="text-xs">{doc.title}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <.empty_state
      :if={@documents == []}
      message="No matching documents"
      icon_name="hero-document-text"
    />
    """
  end

  defp load_documents(socket) do
    actor = socket.assigns.current_user
    q = String.trim(socket.assigns.query)
    category = String.trim(socket.assigns.category)

    query =
      Document
      |> category_filter(category)
      |> text_filter(q)
      |> Ash.Query.sort(category: :asc, path: :asc)
      |> Ash.Query.limit(500)

    assign(socket, :documents, safe(SafeRead.read(query, actor: actor)))
  end

  defp category_filter(query, ""), do: query
  defp category_filter(query, category), do: Ash.Query.filter(query, category == ^category)

  defp text_filter(query, ""), do: query

  defp text_filter(query, q) do
    Ash.Query.filter(
      query,
      fragment("? ILIKE '%' || ? || '%'", title, ^q) or
        fragment("? ILIKE '%' || ? || '%'", path, ^q) or
        fragment("? ILIKE '%' || ? || '%'", body, ^q)
    )
  end

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []
end

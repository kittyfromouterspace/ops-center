defmodule OpsCenterWeb.DocumentLive do
  @moduledoc """
  Planning document detail + edit (B-301). Renders the document body and metadata;
  admins get an edit form (title / category / body) — saving runs `Document.update`,
  which appends a `DocumentRevision` and re-ingests the row into agent memory
  (B-295). Non-admins read only — enforced by the Ash policy; the UI hides the
  controls. Sibling of `BacklogItemLive`.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1, admin?: 1]

  alias OpsCenter.Planning.Document

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         socket
         |> assign(page_title: "Document", id: id, editing: false, action_error: nil)
         |> load_document()}
    end
  end

  @impl true
  def handle_event("edit", _params, socket), do: {:noreply, assign(socket, editing: true, action_error: nil)}

  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, editing: false)}

  def handle_event("save", %{"doc" => params}, socket) do
    if admin?(socket.assigns.current_user) do
      attrs = %{
        title: params["title"],
        category: blank_to_nil(params["category"]),
        body: params["body"]
      }

      case Document.update(socket.assigns.document, attrs, actor: socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(editing: false, action_error: nil)
           |> load_document()
           |> put_flash(:info, "Saved (revision recorded)")}

        {:error, error} ->
          {:noreply, assign(socket, action_error: humanize_error(error))}
      end
    else
      {:noreply, put_flash(socket, :error, "Admins only")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Document" subtitle="Planning store // Narrative corpus" />

    <div :if={@document == nil} class="cyber-card p-8 text-center">
      <p class="text-base-content/40">Document not found</p>
      <.link navigate={~p"/documents"} class="btn btn-sm btn-outline mt-4">Back to documents</.link>
    </div>

    <div :if={@document != nil}>
      <div class="flex flex-wrap items-center gap-3 mb-4">
        <span class="badge badge-sm badge-outline">{@document.category || "—"}</span>
        <span class="font-mono text-xs text-base-content/60">{@document.path}</span>
        <span :if={@document.repo} class="text-xs text-base-content/40">{@document.repo}</span>
        <.link navigate={~p"/documents"} class="btn btn-xs btn-ghost ml-auto">Back</.link>
      </div>

      <h2 class="text-lg font-bold mb-3">{@document.title}</h2>

      <p :if={@action_error} class="text-error text-xs mb-3">{@action_error}</p>

      <div :if={@editing and admin?(@current_user)} class="cyber-card p-4 mb-4">
        <form phx-submit="save" class="flex flex-col gap-2">
          <input
            name="doc[title]"
            value={@document.title}
            class="input input-sm input-bordered"
            placeholder="title"
          />
          <input
            name="doc[category]"
            value={@document.category}
            class="input input-sm input-bordered"
            placeholder="category"
          />
          <textarea
            name="doc[body]"
            class="textarea textarea-bordered w-full font-mono text-xs h-[32rem] bg-base-200"
          ><%= @document.body %></textarea>
          <div class="flex gap-2">
            <button class="btn btn-sm btn-primary" type="submit">Save</button>
            <button class="btn btn-sm btn-ghost" type="button" phx-click="cancel_edit">Cancel</button>
          </div>
        </form>
      </div>

      <div :if={!@editing} class="cyber-card p-5 mb-4">
        <div class="flex items-center justify-between mb-3">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/80">Body</h3>
          <button :if={admin?(@current_user)} class="btn btn-xs btn-outline" phx-click="edit">
            Edit
          </button>
        </div>
        <pre class="whitespace-pre-wrap text-xs bg-base-200 p-4 rounded-lg overflow-auto max-h-[640px] font-mono text-base-content/80">{@document.body || "No body"}</pre>
      </div>

      <div :if={@revisions != []} class="cyber-card p-4">
        <h3 class="font-bold text-xs uppercase tracking-wider text-base-content/50 mb-3">
          Revisions ({length(@revisions)})
        </h3>
        <ul class="flex flex-col gap-1">
          <li :for={r <- @revisions} class="text-xs text-base-content/60 font-mono">
            {format_dt(r.inserted_at)}
          </li>
        </ul>
      </div>
    </div>
    """
  end

  # --- helpers ---

  defp load_document(socket) do
    actor = socket.assigns.current_user

    case Document.get(socket.assigns.id, actor: actor, load: [:revisions]) do
      {:ok, doc} ->
        revisions = doc |> Map.get(:revisions, []) |> sort_revisions()
        assign(socket, document: doc, revisions: revisions)

      _ ->
        assign(socket, document: nil, revisions: [])
    end
  end

  defp sort_revisions(revisions) when is_list(revisions) do
    revisions |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime}) |> Enum.take(20)
  rescue
    _ -> revisions
  end

  defp sort_revisions(_), do: []

  defp format_dt(nil), do: "—"
  defp format_dt(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(s), do: if(String.trim(s) == "", do: nil, else: String.trim(s))

  defp humanize_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, "; ", &Map.get(&1, :message, inspect(&1)))
  end

  defp humanize_error(%Ash.Error.Forbidden{}), do: "Not permitted"
  defp humanize_error(error), do: inspect(error)
end

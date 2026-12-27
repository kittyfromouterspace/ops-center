defmodule OpsCenterWeb.IncidentLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_admin: 1, require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Incidents

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        incident =
          case SafeRead.get(Incident, id, actor: socket.assigns.current_user) do
            {:ok, inc} when not is_nil(inc) -> inc
            _ -> nil
          end

        {:ok,
         socket
         |> assign(page_title: "Incident Review")
         |> assign(:incident, incident)
         |> assign(:draft, (incident && incident.draft_markdown) || "")
         |> assign(:editing, false)}
    end
  end

  @impl true
  def handle_event("edit", _params, socket) do
    {:noreply, assign(socket, :editing, true)}
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply,
     socket
     |> assign(:editing, false)
     |> assign(:draft, socket.assigns.incident.draft_markdown || "")}
  end

  def handle_event("update_draft", %{"draft" => draft}, socket) do
    {:noreply, assign(socket, :draft, draft)}
  end

  # B-5396: "Done editing" keeps the text on this page for Publish. Nothing
  # is stored here: Publish is what checks the text and records who wrote it.
  def handle_event("keep_draft", %{"draft" => draft}, socket) do
    {:noreply, socket |> assign(:draft, draft) |> assign(:editing, false)}
  end

  def handle_event("publish", _params, socket) do
    case require_admin(socket) do
      {:error, socket} ->
        {:noreply, socket}

      :ok ->
        with_fresh(socket, fn fresh ->
          draft = socket.assigns.draft

          if pending_dismissal?(fresh) do
            {:noreply,
             put_flash(
               socket,
               :error,
               "An agent pending dismissal is recorded on this draft — use Discard to confirm it"
             )}
          else
            case Incidents.publish(fresh, draft, reviewer(fresh, draft, socket)) do
              {:ok, updated, siblings} ->
                {:noreply,
                 socket
                 |> put_flash(:info, publish_flash(siblings))
                 |> assign(:incident, updated)
                 |> assign(:draft, updated.draft_markdown || draft)
                 |> assign(:editing, false)}

              {:error, reason} ->
                {:noreply, put_flash(socket, :error, "Failed to publish: #{describe(reason)}")}
            end
          end
        end)
    end
  end

  def handle_event("discard", _params, socket) do
    case require_admin(socket) do
      {:error, socket} ->
        {:noreply, socket}

      :ok ->
        with_fresh(socket, fn fresh ->
          operator = %{id: socket.assigns.current_user.id, kind: :human}
          # Confirming an agent's pending dismissal preserves its reason.
          reason = if pending_dismissal?(fresh), do: fresh.discarded_reason

          case Incidents.dismiss(fresh, reason, operator) do
            {:ok, updated, siblings} ->
              {:noreply,
               socket
               |> put_flash(:info, dismiss_flash(siblings))
               |> assign(:incident, updated)
               |> assign(:draft, updated.draft_markdown || "")
               |> assign(:editing, false)}

            {:error, reason} ->
              {:noreply, put_flash(socket, :error, "Failed to discard: #{describe(reason)}")}
          end
        end)
    end
  end

  def handle_event("undismiss", _params, socket) do
    case require_admin(socket) do
      {:error, socket} ->
        {:noreply, socket}

      :ok ->
        with_fresh(socket, fn fresh ->
          case Incidents.undismiss(fresh) do
            {:ok, updated} ->
              {:noreply,
               socket
               |> put_flash(:info, "Dismissal reversed; the series is back in the review queue")
               |> assign(:incident, updated)
               |> assign(:draft, updated.draft_markdown || "")
               |> assign(:editing, false)}

            {:error, reason} ->
              {:noreply, put_flash(socket, :error, "Failed to undismiss: #{describe(reason)}")}
          end
        end)
    end
  end

  def handle_event("unpublish", _params, socket) do
    case require_admin(socket) do
      {:error, socket} ->
        {:noreply, socket}

      :ok ->
        with_fresh(socket, fn fresh ->
          case Incidents.unpublish(fresh) do
            {:ok, updated} ->
              {:noreply,
               socket
               |> put_flash(:info, "Incident returned to draft")
               |> assign(:incident, updated)
               |> assign(:draft, updated.draft_markdown || "")
               |> assign(:editing, false)}

            {:error, reason} ->
              {:noreply, put_flash(socket, :error, "Failed to unpublish: #{describe(reason)}")}
          end
        end)
    end
  end

  # Re-read the row at action time and refuse when it changed since mount —
  # the expected Gate A flow is an agent shadow review landing while this
  # page is open, and publishing the stale snapshot would silently overwrite
  # it (and misattribute the authorship comparison).
  defp with_fresh(socket, fun) do
    snapshot = socket.assigns.incident

    case SafeRead.get(Incident, snapshot.id, actor: socket.assigns.current_user) do
      {:ok, %Incident{} = fresh} ->
        if fresh.draft_markdown == snapshot.draft_markdown and
             fresh.reviewed_at == snapshot.reviewed_at and
             fresh.status == snapshot.status do
          fun.(fresh)
        else
          {:noreply,
           put_flash(
             socket,
             :error,
             "This incident changed since you opened it (an agent review may have landed). Reload the page before acting."
           )}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Incident not found")}
    end
  end

  defp pending_dismissal?(%Incident{status: :draft, discarded_reason: reason}) when is_binary(reason),
    do: String.starts_with?(reason, "no incident:")

  defp pending_dismissal?(_incident), do: false

  defp draft_changed?(incident, draft), do: (incident.draft_markdown || "") != (draft || "")

  defp undismissable?(%Incident{status: :discarded, discarded_reason: reason}),
    do: reason not in Incidents.anchor_excluded_reasons()

  defp undismissable?(_incident), do: false

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Incident Review" subtitle="Post-incident draft // Review, edit, publish" />

    <div :if={@incident == nil} class="cyber-card p-8 text-center">
      <p class="text-base-content/40">Incident not found</p>
      <.link navigate="/incidents" class="btn btn-sm btn-outline mt-4">Back to incidents</.link>
    </div>

    <div :if={@incident != nil}>
      <div class="flex items-center gap-4 mb-6">
        <span class={[
          "badge font-mono",
          @incident.status == :draft && "badge-warning",
          @incident.status == :published && "badge-success",
          @incident.status == :discarded && "badge-ghost"
        ]}>
          {@incident.status}
        </span>
        <span class="text-sm text-base-content/60">
          {@incident.rule_module && short_module(@incident.rule_module)}
          <%= if @incident.scope_key do %>
            <span class="mx-1">/</span>{@incident.scope_key}
          <% end %>
        </span>
        <span
          :if={@incident.severity_peak}
          class={[
            "badge badge-sm",
            @incident.severity_peak == :critical && "badge-error",
            @incident.severity_peak == :warning && "badge-warning"
          ]}
        >
          {@incident.severity_peak}
        </span>
        <span :if={@incident.reviewed_by_kind == :agent} class="badge badge-sm badge-info">
          written by agent
        </span>
        <span :if={@incident.recurrence_count > 0} class="badge badge-sm badge-ghost">
          recurred {@incident.recurrence_count}×
        </span>
      </div>

      <div :if={pending_dismissal?(@incident)} class="cyber-card p-4 mb-4 border-warning">
        <span class="badge badge-warning mr-2">pending dismissal</span>
        <span class="text-sm">{@incident.discarded_reason} — Discard confirms it; Publish is disabled while it stands.</span>
      </div>

      <div class="grid grid-cols-1 lg:grid-cols-3 gap-4 mb-6">
        <.stat_card title="Opened" value={format_dt(@incident.opened_at)} />
        <.stat_card title="Resolved" value={format_dt(@incident.resolved_at)} />
        <.stat_card title="MTTR" value={format_mttr(@incident.mttr_seconds)} />
      </div>

      <div class="cyber-card p-5 mb-4">
        <div class="flex items-center justify-between mb-3">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/80">
            Draft Post-Mortem
          </h3>
          <div :if={@incident.status == :draft} class="flex gap-2">
            <button
              :if={!@editing}
              id="draft-edit"
              type="button"
              class="btn btn-sm btn-outline"
              phx-click="edit"
            >
              Edit
            </button>
            <button
              :if={@editing}
              id="draft-cancel"
              type="button"
              class="btn btn-sm btn-ghost"
              phx-click="cancel_edit"
            >
              Cancel
            </button>
          </div>
        </div>

        <%!-- B-5396: a form with a named field, so the edits reach the page. --%>
        <.form
          :if={@editing}
          for={%{}}
          id="draft-form"
          phx-change="update_draft"
          phx-submit="keep_draft"
        >
          <label for="draft-field" class="sr-only">Draft text</label>
          <textarea
            id="draft-field"
            name="draft"
            class="textarea textarea-bordered w-full font-mono text-xs h-96 bg-base-200"
            phx-debounce="300"
          >{@draft}</textarea>
          <div class="flex flex-wrap items-center justify-between gap-3 mt-2">
            <p class="text-xs text-base-content/60">
              Your changes stay on this page until you publish. Nothing is stored before that.
            </p>
            <.button type="submit" variant="primary" size="sm">Done editing</.button>
          </div>
        </.form>

        <div :if={!@editing} class="prose prose-sm max-w-none">
          <pre
            id="draft-text"
            class="whitespace-pre-wrap text-xs bg-base-200 p-4 rounded-lg overflow-auto max-h-[500px] font-mono text-base-content/80"
          >{if @draft in [nil, ""], do: "No draft content", else: @draft}</pre>
        </div>
        <p
          :if={@incident.status == :draft and draft_changed?(@incident, @draft)}
          id="draft-unpublished"
          class="text-xs text-warning mt-2"
        >
          You changed this draft. Publish to store your changes; leaving the page drops them.
        </p>
      </div>

      <%!-- B-5398: publishing and dismissing are admin actions --%>
      <div :if={@incident.status == :draft and can?(@current_user, :admin)} class="flex gap-3">
        <button
          :if={!pending_dismissal?(@incident)}
          id="draft-publish"
          class="btn btn-sm btn-success"
          phx-click="publish"
        >
          Publish
        </button>
        <button class="btn btn-sm btn-ghost text-error" phx-click="discard">
          {if pending_dismissal?(@incident), do: "Confirm dismissal", else: "Discard"}
        </button>
      </div>

      <div :if={undismissable?(@incident)} class="flex items-center gap-3 mt-4">
        <span class="text-xs text-base-content/40">
          Discarded — {@incident.discarded_reason || "no reason recorded"}
        </span>
        <button :if={can?(@current_user, :admin)} class="btn btn-xs btn-ghost" phx-click="undismiss">
          Undismiss
        </button>
      </div>

      <div :if={@incident.follow_up_numbers != []} class="cyber-card p-4 mt-4">
        <h3 class="font-bold text-xs tracking-wider uppercase text-base-content/50 mb-2">
          Follow-ups filed
        </h3>
        <div class="flex flex-wrap gap-2">
          <.link
            :for={number <- @incident.follow_up_numbers}
            navigate={"/backlog/#{number}"}
            class="btn btn-xs btn-outline font-mono"
          >
            {number}
          </.link>
        </div>
      </div>

      <div :if={@incident.status == :published} class="flex items-center gap-3 mt-4">
        <span class="text-xs text-base-content/40">
          Published {format_dt(@incident.published_at)} ·
          reviewed by {author_kind(@incident.reviewed_by_kind)}
        </span>
        <button :if={can?(@current_user, :admin)} class="btn btn-xs btn-ghost" phx-click="unpublish">
          Unpublish
        </button>
      </div>
    </div>
    """
  end

  # A human publishing an agent's shadow review keeps the agent as the author
  # (Gate A: the human approved, they did not write it). Editing the body before
  # publishing flips the attribution to the human, which is what makes the
  # Gate B quality metric ("published without edits") measurable.
  defp reviewer(%Incident{} = incident, draft, socket) do
    current_user = socket.assigns.current_user

    if incident.reviewed_by_kind == :agent and incident.reviewed_by_user_id != nil and
         draft == incident.draft_markdown do
      %{id: incident.reviewed_by_user_id, kind: :agent, publisher_id: current_user.id}
    else
      %{id: current_user.id, kind: :human, publisher_id: current_user.id}
    end
  end

  defp publish_flash([]), do: "Incident published"

  defp publish_flash(siblings), do: "Incident published; #{length(siblings)} duplicate drafts superseded"

  defp dismiss_flash([]), do: "Incident discarded; the series is now anchored"

  defp dismiss_flash(siblings), do: "Incident discarded; #{length(siblings)} duplicate drafts superseded"

  defp author_kind(:agent), do: "agent"
  defp author_kind(:human), do: "human"
  defp author_kind(_), do: "—"

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(:possible_secret), do: "the text looks like it contains a secret"
  defp describe(:contended), do: "the series is being written concurrently; try again shortly"
  defp describe(:not_found), do: "the incident no longer exists"
  defp describe({:series_mismatch, _series}), do: "the incident belongs to a different series"
  defp describe({:not_draft, status}), do: "the row is #{status}, not a draft"
  defp describe({:not_published, status}), do: "the row is #{status}, not published"
  defp describe({:not_discarded, status}), do: "the row is #{status}, not discarded"

  defp describe({:internal_discard, reason}), do: "the row is an internal dedupe record (#{reason})"

  defp describe(reason), do: inspect(reason)

  # (nil clause removed: Elixir 1.20's type system proves short_module/1 is only
  # called with a module string, so the nil fallback was unreachable)
  defp short_module(mod), do: mod |> String.split(".") |> List.last() || mod

  defp format_dt(nil), do: "—"
  defp format_dt(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp format_mttr(nil), do: "—"
  defp format_mttr(sec) when sec < 60, do: "#{sec}s"
  defp format_mttr(sec), do: "#{div(sec, 60)}m #{rem(sec, 60)}s"
end

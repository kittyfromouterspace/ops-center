defmodule OpsCenterWeb.LogAnalysisLive do
  @moduledoc """
  One log finding, at `/log-analysis/:id` (B-5397). The list of findings is
  the Findings tab of Logs (`OpsCenterWeb.LogsLive.FindingsTab`); this page
  links back to it.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.LogsLive.FindingsTab

  require Ash.Query

  @back "/logs?tab=findings"

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket), do: Broadcaster.subscribe(:alerts)
        {:ok, assign(socket, page_title: "Log finding", finding: nil, finding_id: nil)}
    end
  end

  @impl true
  def handle_params(%{"id" => id}, _url, socket) do
    if Map.has_key?(socket.assigns, :finding_id) do
      {:noreply, socket |> assign(:finding_id, id) |> load_finding()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:alerts, _payload}, socket), do: {:noreply, load_finding(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event(action, %{"id" => id}, socket) when action in ["acknowledge", "resolve", "mute"] do
    user = socket.assigns.current_user

    result =
      with {:ok, finding} <- LogFinding.get(id, actor: user) do
        case action do
          "acknowledge" -> LogFinding.acknowledge(finding, actor: user)
          "resolve" -> LogFinding.resolve(finding, actor: user)
          "mute" -> LogFinding.mute(finding, actor: user)
        end
      end

    case result do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, done(action)) |> load_finding()}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not change the finding. Try again.")}
    end
  end

  defp done("acknowledge"), do: "Finding acknowledged."
  defp done("resolve"), do: "Finding resolved."
  defp done("mute"), do: "Finding muted."

  defp load_finding(%{assigns: %{finding_id: nil}} = socket), do: socket

  defp load_finding(socket) do
    finding =
      case Ecto.UUID.cast(socket.assigns.finding_id) do
        {:ok, uuid} ->
          LogFinding
          |> Ash.Query.filter(id == ^uuid)
          # authz: fleet-operator only (require_infrastructure_access in mount)
          |> Ash.read_one(authorize?: false)
          |> case do
            {:ok, f} -> f
            _ -> nil
          end

        :error ->
          nil
      end

    assign(socket, :finding, finding)
  end

  defp detected(nil), do: "—"
  defp detected(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title="Log finding"
      subtitle="What log analysis found, the log lines behind it, and what to do with it."
    >
      <:actions>
        <.link navigate={back()} class="btn btn-ghost btn-sm">
          <.icon name="hero-arrow-left" class="size-4" /> All findings
        </.link>
      </:actions>
    </.page_header>

    <.empty_state
      :if={is_nil(@finding)}
      message="This finding does not exist or was removed."
      icon_name="hero-magnifying-glass"
    />

    <div :if={@finding} class="cyber-card p-4 space-y-4">
      <div class="flex flex-wrap items-center gap-2">
        <span class={"badge badge-sm #{elem(FindingsTab.severity_badge(@finding.severity), 0)}"}>
          {elem(FindingsTab.severity_badge(@finding.severity), 1)}
        </span>
        <span class="text-sm font-mono text-primary">{FindingsTab.rule_label(@finding.rule_name)}</span>
        <span class="text-sm text-base-content/70">{@finding.scope_key || "system"}</span>
        <span class="text-sm text-base-content/70">{OpsCenterWeb.Labels.status(@finding.status)}</span>
      </div>

      <p class="text-base text-base-content/90">{@finding.message}</p>

      <p class="text-xs text-base-content/70">Detected {detected(@finding.detected_at)}</p>

      <div class="flex gap-2">
        <button phx-click="acknowledge" phx-value-id={@finding.id} class="btn btn-sm btn-primary">
          Acknowledge
        </button>
        <button phx-click="resolve" phx-value-id={@finding.id} class="btn btn-sm btn-ghost">
          Resolve
        </button>
        <button phx-click="mute" phx-value-id={@finding.id} class="btn btn-sm btn-ghost">
          Mute
        </button>
      </div>

      <div :if={@finding.agent_context}>
        <h2 class="text-sm font-bold text-primary mb-2">Context for agents</h2>
        <div class="bg-base-300/10 rounded-lg p-3 text-xs font-mono text-base-content/80 whitespace-pre-wrap max-h-96 overflow-y-auto">
          {@finding.agent_context}
        </div>
      </div>

      <div :if={@finding.evidence && @finding.evidence != %{}}>
        <h2 class="text-sm font-bold text-primary mb-2">Log lines</h2>
        <.evidence entries={Map.get(@finding.evidence, "entries", [])} />
      </div>
    </div>
    """
  end

  defp back, do: @back

  attr :entries, :list, required: true

  defp evidence(assigns) do
    ~H"""
    <div class="bg-base-300/10 rounded-lg p-3 text-xs font-mono space-y-1 max-h-60 overflow-y-auto">
      <div :if={@entries == []} class="text-base-content/70">No log lines kept.</div>
      <div :for={entry <- @entries} class="flex gap-2 text-base-content/80">
        <span class="text-base-content/70 shrink-0">{entry["_time"] || "?"}</span>
        <span class={[
          "shrink-0",
          case entry["level"] do
            "error" -> "text-error"
            "warning" -> "text-warning"
            _ -> "text-base-content/70"
          end
        ]}>
          {entry["level"] || "?"}
        </span>
        <span class="truncate">{entry["_msg"] || ""}</span>
      </div>
    </div>
    """
  end
end

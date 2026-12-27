defmodule OpsCenterWeb.CampaignLive do
  @moduledoc """
  Drill-down for one campaign (B-3262).

  The timeline is a LiveView stream: code, approvals, app KPIs, traffic and
  external observations share one ordered `campaign_events`/`campaign_activity`
  trail. Human verdicts are the only mutating action exposed here.
  """

  use OpsCenterWeb, :live_view

  alias OpsCenter.Campaigns
  alias OpsCenter.Domain.Campaign
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  @lanes [
    {"lane-code", "code"},
    {"lane-approvals", "approvals"},
    {"lane-app-kpis", "app KPIs"},
    {"lane-traffic", "traffic"},
    {"lane-external", "external"}
  ]

  @impl true
  def mount(%{"slug" => slug}, _session, socket) do
    case find_campaign(slug, socket.assigns.current_user) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/campaigns")}

      campaign ->
        if connected?(socket), do: Broadcaster.subscribe(:campaigns)

        {:ok,
         socket
         |> assign(:campaign, campaign)
         |> assign(:page_title, campaign.name)
         |> assign(:form, to_form(%{"summary" => ""}))
         |> assign(
           :may_record_verdict,
           may_record_verdict?(socket.assigns.current_user, campaign)
         )
         |> assign(:lanes, @lanes)
         |> load_timeline()}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load_timeline(socket)}

  def handle_event("verdict", %{"summary" => summary}, socket) do
    campaign = socket.assigns.campaign
    user = socket.assigns.current_user

    if may_record_verdict?(user, campaign) do
      record_verdict(socket, campaign, user, summary)
    else
      {:noreply, put_flash(socket, :error, "Only an operator or the project's owner can record a verdict")}
    end
  end

  defp record_verdict(socket, campaign, user, summary) do
    case Campaigns.record_verdict(campaign, :human, summary, socket.assigns.signals, user.email) do
      {:ok, _activity} ->
        {:noreply,
         socket
         |> put_flash(:info, "Verdict recorded")
         |> load_timeline()}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not record the verdict")}
    end
  end

  @impl true
  def handle_info(_message, socket), do: {:noreply, load_timeline(socket)}

  # B-4847: a human verdict resumes a paused campaign; any signed-in user could
  # record one. Fleet operators, and the owner/admin members of the campaign's
  # project, may.
  defp may_record_verdict?(user, campaign) do
    OpsCenter.Access.fleet_operator?(user) or project_manager?(user, campaign.project_slug)
  end

  defp project_manager?(%{id: user_id}, slug) when is_binary(slug) do
    # authz: authorization helper: decides whether the actor manages the project
    case OpsCenter.Domain.Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %{id: project_id}} ->
        OpsCenter.Domain.ProjectMembership
        |> Ash.Query.filter(user_id == ^user_id and project_id == ^project_id and role in [:owner, :admin])
        # authz: authorization helper: decides whether the actor manages the project
        |> Ash.exists?(authorize?: false)

      _ ->
        false
    end
  end

  defp project_manager?(_, _), do: false

  defp find_campaign(slug, actor) do
    # B-5398: a campaign of a mission the actor cannot see is "not found".
    case Campaign |> Ash.Query.filter(slug == ^slug) |> Ash.read_one(actor: actor) do
      {:ok, %{project_slug: project_slug} = campaign} ->
        if OpsCenter.Access.fleet_operator?(actor) or
             OpsCenter.Access.project_access?(actor, project_slug),
           do: campaign

      _ ->
        nil
    end
  end

  defp load_timeline(socket) do
    rows = Campaigns.timeline(socket.assigns.campaign.id)

    socket
    |> assign(:signals, Enum.map(rows, &%{source_ref: to_string(&1.id)}))
    |> stream(:timeline, rows, reset: true)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="campaign-detail" class="space-y-6">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 class="text-lg font-bold tracking-wider uppercase text-primary glow-cyan">
            {@campaign.name}
          </h1>
          <p class="text-xs text-base-content/50 font-mono">
            {@campaign.project_slug} · {@campaign.stage |> Atom.to_string() |> String.upcase()} · {@campaign.mode}
          </p>
        </div>
        <button
          id="refresh-campaign"
          phx-click="refresh"
          class="btn btn-xs btn-ghost hover:text-primary transition-colors"
        >
          <.icon name="hero-arrow-path" class="w-3 h-3" /> Refresh
        </button>
      </div>

      <%!-- B-5398: only for who may record one (fleet operator or a mission manager) --%>
      <div :if={@may_record_verdict} class="cyber-card p-4">
        <h2 class="text-xs font-bold tracking-wider uppercase text-primary mb-3">Verdict</h2>
        <p class="text-xs text-base-content/50 mb-3">
          Every irreversible action needs a human. A verdict cites the signals below.
        </p>
        <.form
          for={@form}
          id="verdict-form"
          phx-submit="verdict"
          class="flex flex-wrap items-end gap-3"
        >
          <.input field={@form[:summary]} label="Verdict summary" placeholder="scale / hold / stop" />
          <button type="submit" class="btn btn-sm btn-primary">Record verdict</button>
        </.form>
      </div>

      <div class="cyber-card p-4">
        <h2 class="text-xs font-bold tracking-wider uppercase text-primary mb-3">Timeline</h2>
        <div class="flex flex-wrap gap-2 mb-3">
          <span :for={{id, label} <- @lanes} id={id} class="badge badge-xs badge-outline">
            {label}
          </span>
        </div>
        <div id="campaign-timeline" phx-update="stream" class="space-y-2">
          <div id="timeline-empty" class="hidden only:block text-xs text-base-content/40 italic">
            No events yet.
          </div>
          <div
            :for={{id, row} <- @streams.timeline}
            id={id}
            class="flex flex-wrap items-center gap-2 text-xs border-l border-primary/20 pl-3 py-1"
          >
            <span class="badge badge-xs badge-ghost">{lane(row)}</span>
            <span class="font-mono text-primary/70">
              {to_string(row.inserted_at)}
            </span>
            <span class="text-base-content/70">
              {to_string(
                Map.get(row, :action) || Map.get(row, :metric_key) || Map.get(row, :source) ||
                  Map.get(row, :kind)
              )}
            </span>
            <span :if={Map.get(row, :summary)} class="truncate text-base-content/50">
              {Map.get(row, :summary)}
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp lane(%{kind: :activity, action: action}) when action in [:approved, :verdict], do: "approvals"

  defp lane(%{kind: :activity}), do: "code"
  defp lane(%{source: :app_metrics}), do: "app KPIs"
  defp lane(%{source: :traffic}), do: "traffic"
  defp lane(%{source: :forge}), do: "approvals"
  defp lane(%{source: :deploy}), do: "code"
  defp lane(_row), do: "external"
end

defmodule OpsCenterWeb.NotificationPreferencesLive do
  @moduledoc """
  B-2317: the signed-in user's own push preferences — a default row and an
  optional override per project. Same store as
  `/api/v1/notification-preferences` (the phone).

  Preferences shape what reaches the PHONE. What you can see on the board is
  your role and project membership, not this page.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Domain.Project
  alias OpsCenter.Monitoring.Category

  require Ash.Query

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: OpsCenterWeb.Nav.title(:notifications))
     |> assign(categories: Category.all(), tiers: NotificationPreference.tiers())
     |> load()}
  end

  defp load(socket) do
    user = socket.assigns.current_user

    rows =
      NotificationPreference
      |> Ash.Query.filter(user_id == ^user.id)
      |> Ash.read!(actor: user)
      |> Map.new(&{&1.project_id, &1})

    projects = Project |> Ash.Query.sort(:slug) |> Ash.read!(actor: user)

    scopes = [{nil, "Default (all my projects)"} | Enum.map(projects, &{&1.id, &1.slug})]

    assign(socket, rows: rows, scopes: scopes)
  end

  @impl true
  def handle_event("save", params, socket) do
    user = socket.assigns.current_user
    project_id = blank_to_nil(params["project_id"])

    categories =
      case params["categories"] do
        list when is_list(list) and list != [] ->
          Enum.flat_map(list, fn c -> Enum.filter(Category.all(), &(Atom.to_string(&1) == c)) end)

        _ ->
          nil
      end

    tier =
      Enum.find(
        NotificationPreference.tiers(),
        :notify,
        &(Atom.to_string(&1) == params["min_tier"])
      )

    case NotificationPreference.set(
           %{
             project_id: project_id,
             min_tier: tier,
             categories: categories,
             include_affected: params["include_affected"] == "true"
           },
           actor: user
         ) do
      {:ok, _} -> {:noreply, socket |> put_flash(:info, "Saved") |> load()}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not save preference")}
    end
  end

  def handle_event("reset", %{"id" => id}, socket) do
    user = socket.assigns.current_user

    with {:ok, row} <- Ash.get(NotificationPreference, id, actor: user),
         :ok <- Ash.destroy(row, actor: user) do
      {:noreply, socket |> put_flash(:info, "Back to the default") |> load()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not reset")}
    end
  end

  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:notifications)}
      subtitle="What reaches your phone. Mission Control always shows everything you can see."
    />

    <p class="text-xs text-base-content/60 mb-4 max-w-3xl">
      You are pushed alerts your projects own (and, as an admin, every paging or notifying alert).
      Alerts a project is only affected by through a shared host stay on the board unless you
      tick "host alerts". Viewers are never pushed. While an agent has claimed a batch, its
      alerts do not notify at all.
    </p>

    <div class="space-y-3">
      <.form
        :for={{project_id, label} <- @scopes}
        for={%{}}
        id={"pref-#{project_id || "default"}"}
        phx-submit="save"
        class="cyber-card p-3 flex flex-wrap items-center gap-3"
      >
        <% row = Map.get(@rows, project_id) %>
        <input type="hidden" name="project_id" value={project_id || ""} />
        <span class="font-mono text-sm w-56">{label}</span>

        <select name="min_tier" class="select select-xs select-bordered font-mono">
          <option :for={t <- @tiers} value={t} selected={((row && row.min_tier) || :notify) == t}>
            {tier_label(t)}
          </option>
        </select>

        <div class="flex flex-wrap gap-2">
          <label :for={c <- @categories} class="flex items-center gap-1 text-xs font-mono">
            <input
              type="checkbox"
              name="categories[]"
              value={c}
              class="checkbox checkbox-xs"
              checked={row && row.categories && c in row.categories}
            />
            {c}
          </label>
        </div>

        <label class="flex items-center gap-1 text-xs">
          <input
            type="checkbox"
            name="include_affected"
            value="true"
            class="checkbox checkbox-xs"
            checked={row && row.include_affected}
          /> host alerts
        </label>

        <button type="submit" class="btn btn-xs btn-primary">Save</button>
        <.button
          :if={row}
          type="button"
          id={"pref-reset-#{row.id}"}
          variant="ghost"
          size="xs"
          phx-click="reset"
          phx-value-id={row.id}
          confirm="Reset these notification settings to the default? Your choices here are removed."
        >
          Reset
        </.button>
        <span :if={is_nil(row)} class="text-xs text-base-content/40">using defaults</span>
      </.form>
    </div>
    <p class="text-xs text-base-content/40 mt-2">No category ticked = all categories.</p>
    """
  end

  defp tier_label(:notify), do: "page + notify"
  defp tier_label(:page), do: "page only"
  defp tier_label(:off), do: "off"
end

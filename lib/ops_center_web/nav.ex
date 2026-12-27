defmodule OpsCenterWeb.Nav do
  @moduledoc """
  The sidebar as data (B-5063).

  `sections/2` builds the role-filtered sections. Core's layout renders them
  (`OpsCenterWeb.Layouts.app/1`), and `GET /nav` (`OpsCenterWeb.NavController`)
  serves the same data as JSON to the signed-in browser, so an add-on page
  mounted under ops center's origin (Agents at `/agents`) shows ops center's
  sidebar. One list, so the two cannot drift.

  A section is `%{id, title, items}` (`title` nil for the top block; an
  add-on section also carries `addon: slug`). An item is `%{id, label, icon,
  href}` plus, where they apply, `badge` (a count), `status` (a mission's
  roll-up) and `addon: true` (another application: a full page load).
  """

  alias OpsCenter.MissionControl
  alias OpsCenterWeb.Can
  alias OpsCenterWeb.Live.AuthHelpers

  require Ash.Query

  @type data :: %{
          required(:projects) => [map()],
          required(:statuses) => %{optional(term()) => atom()},
          required(:approvals_count) => non_neg_integer(),
          optional(:incidents_count) => non_neg_integer(),
          optional(:inbox_count) => non_neg_integer(),
          required(:addons) => [map()]
        }

  @doc """
  What the sidebar needs for `user`: the missions they can see (with their
  roll-up status), the approvals count (admins) and the healthy add-ons.
  """
  @spec load(map() | nil, keyword()) :: data()
  def load(user, opts \\ [])

  def load(nil, _opts),
    do: %{projects: [], statuses: %{}, approvals_count: 0, incidents_count: 0, inbox_count: 0, addons: []}

  def load(user, opts) do
    summaries = MissionControl.dashboard(user).project_summaries

    projects =
      summaries
      |> Enum.map(& &1.project)
      |> filter_projects(user, opts)
      |> Enum.sort_by(&String.downcase(&1.name || ""))

    # B-5057: the Approvals badge (admins only; proposals only, the add-on's
    # cards would cost an HTTP call on every page).
    approvals_count =
      if user.platform_role == :admin, do: OpsCenter.Approvals.pending_count(user), else: 0

    %{
      projects: projects,
      statuses: Map.new(summaries, &{&1.project.id, &1.pill}),
      approvals_count: approvals_count,
      # B-5397: the Incidents badge, unreviewed post-incident reviews.
      incidents_count: incidents_count(user),
      # B-5425: the Inbox badge, questions plus pending assignments.
      inbox_count: OpsCenter.Planning.Inbox.counts(user).total,
      # B-5059: a section per healthy add-on with a UI (cache only, no HTTP).
      addons: OpsCenter.Addons.nav_for(user)
    }
  end

  defp incidents_count(%{platform_role: role} = user) when role in [:admin, :user] do
    OpsCenter.Domain.Incident
    |> Ash.Query.for_read(:unreviewed, %{}, actor: user)
    |> Ash.count(actor: user)
    |> case do
      {:ok, n} -> n
      _ -> 0
    end
  end

  defp incidents_count(_user), do: 0

  # The LiveView path filters through the socket (AuthHelpers, memberships
  # already loaded); the JSON path has only the user and applies the same
  # rule: fleet operators see every project, anyone else their memberships.
  defp filter_projects(projects, _user, socket: socket), do: AuthHelpers.filter_projects(projects, socket)

  defp filter_projects(projects, user, _opts) do
    if OpsCenter.Access.fleet_operator?(user) do
      projects
    else
      ids =
        case OpsCenter.Domain.ProjectMembership
             |> Ash.Query.filter(user_id == ^user.id)
             # authz: the actor's own memberships (filtered by user_id)
             |> OpsCenter.Ash.SafeRead.read(authorize?: false) do
          {:ok, memberships} -> MapSet.new(memberships, & &1.project_id)
          _ -> MapSet.new()
        end

      Enum.filter(projects, &MapSet.member?(ids, &1.id))
    end
  end

  # B-5402: the sidebar label and the page title are one string, kept here
  # (docs/glossary.md). A page renders `<.page_header title={Nav.title(:id)}>`.
  @titles %{
    dashboard: "Mission Control",
    approvals: "Approvals",
    inbox: "Inbox",
    incidents: "Incidents",
    backlog: "Backlog",
    documents: "Documents",
    missions: "Missions",
    deployments: "Deployments",
    drift: "Drift",
    platform: "Platform health",
    slo_attainment: "SLOs",
    servers: "Servers",
    databases: "Databases",
    logs: "Logs",
    host_security: "Host security",
    secrets: "Secrets",
    cost_allocation: "Cost",
    alerts: "Alerts",
    activity: "Activity",
    audit: "Audit",
    reboot_waves: "Reboot waves",
    users: "Users",
    settings: "System settings",
    notifications: "Notifications",
    security: "Account"
  }

  @doc "The title of a core page, which is also its sidebar label (B-5402)."
  @spec title(atom()) :: String.t()
  def title(id), do: Map.fetch!(@titles, id)

  @doc "The sidebar sections for `user`, given `load/2`'s data."
  @spec sections(map() | nil, data()) :: [map()]
  def sections(user, data) do
    # B-5398: an entry shows only when its page opens for this user; the
    # same predicate guards the page (OpsCenterWeb.Can).
    admin? = Can.can?(user, :admin)
    fleet? = Can.can?(user, :fleet)
    staff? = Can.can?(user, :staff)

    # B-5397: the tree. "Needs you" work at the top, then missions, then
    # delivery, infrastructure, add-ons, admin and personal pages.
    Enum.reject(
      [
        section(:main, nil, [
          fleet? && item(:dashboard, "hero-command-line", "/"),
          # B-5404: changes, automation and traffic, moved off Mission Control
          fleet? && item(:activity, "hero-clock", "/activity"),
          admin? &&
            Map.put(
              item(:approvals, "hero-hand-raised", "/approvals"),
              :badge,
              data.approvals_count
            ),
          # B-5425: for every role; what is waiting for the person.
          Map.put(item(:inbox, "hero-inbox", "/inbox"), :badge, Map.get(data, :inbox_count, 0)),
          fleet? &&
            Map.put(
              item(:incidents, "hero-fire", "/incidents"),
              :badge,
              Map.get(data, :incidents_count, 0)
            ),
          fleet? && item(:backlog, "hero-queue-list", "/backlog"),
          fleet? && item(:documents, "hero-document-text", "/documents")
        ]),
        %{
          id: :missions,
          title: title(:missions),
          href: "/missions",
          items: Enum.map(data.projects, &mission(&1, data))
        },
        section(:delivery, "Delivery", [
          staff? && item(:deployments, "hero-rocket-launch", "/deployments"),
          fleet? && item(:drift, "hero-arrows-right-left", "/drift"),
          fleet? && item(:slo_attainment, "hero-chart-bar", "/slo-attainment")
        ]),
        section(:infrastructure, "Infrastructure", [
          fleet? && item(:servers, "hero-server", "/servers"),
          fleet? && item(:platform, "hero-heart", "/platform"),
          fleet? && item(:databases, "hero-circle-stack", "/databases"),
          staff? && item(:logs, "hero-signal", "/logs"),
          fleet? && item(:host_security, "hero-bug-ant", "/host-security"),
          admin? && item(:secrets, "hero-key", "/secrets"),
          fleet? && item(:cost_allocation, "hero-banknotes", "/cost-allocation")
        ])
      ] ++
        Enum.map(data.addons, &addon_section/1) ++
        [
          section(:admin, "Admin", [
            admin? && item(:audit, "hero-shield-check", "/audit"),
            admin? && item(:reboot_waves, "hero-arrow-path", "/reboot-waves"),
            admin? && item(:users, "hero-user-group", "/users"),
            admin? && item(:settings, "hero-adjustments-horizontal", "/settings")
          ]),
          section(:personal, "Personal", [
            item(:notifications, "hero-bell", "/notifications"),
            item(:security, "hero-shield-check", "/security")
          ])
        ],
      &(&1.items == [] and &1.id != :missions)
    )
  end

  @doc "The JSON form of `sections/2` served by `GET /nav`."
  @spec to_json([map()]) :: map()
  def to_json(sections) do
    %{
      sections:
        for s <- sections do
          %{
            title: s.title,
            items:
              for i <- s.items do
                %{label: i.label, icon: i.icon, href: i.href}
                |> put_if(:badge, i[:badge])
                |> put_if(:status, i[:status] && to_string(i[:status]))
              end
          }
        end
    }
  end

  defp section(id, title, items), do: %{id: id, title: title, items: Enum.filter(items, & &1)}

  defp item(id, icon, href), do: %{id: id, label: title(id), icon: icon, href: href}

  defp mission(project, data) do
    %{
      id: {:mission, project.id},
      label: project.name,
      icon: nil,
      href: "/missions/#{project.slug}",
      status: Map.get(data.statuses, project.id),
      project: project
    }
  end

  defp addon_section(addon) do
    %{
      id: {:addon, addon.slug},
      addon: addon.slug,
      title: addon.name,
      items:
        for i <- addon.items do
          %{
            id: {:addon, addon.slug, i.href},
            label: i.label,
            icon: i.icon || "hero-puzzle-piece",
            href: i.href,
            addon: true
          }
        end
    }
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)
end

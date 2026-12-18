defmodule OpsCenter.Notifications.Audience do
  @moduledoc """
  Who gets PUSHED about an alert (B-2317).

  Before this, every registered device received every alert. Now:

    * **admins** — every alert at `:page`/`:notify` tier, as before, unless their
      own preferences narrow it;
    * **members of an affected project** (role owner/admin/member) — alerts the
      project owns or shares (a database). Alerts it is only affected by through
      a HOST are board-only unless the member opts in (`include_affected`);
    * **viewers** — board only, never pushed;
    * everyone else, including full-access `user`s with no membership — nothing.
      What they can SEE is unchanged (the read policy); what buzzes their phone
      is now about their projects.

  A user's `NotificationPreference` for the alert's project wins over their
  default row (`project_id = nil`), which wins over the built-in default.
  `decide/4` is pure; `user_ids_for/2` does the reads.
  """

  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership

  require Ash.Query
  require Logger

  @tier_rank %{page: 2, notify: 1, off: 99}

  @type candidate :: %{user_id: String.t(), admin?: boolean(), via: %{String.t() => atom()}}
  @type pref :: %{
          project_id: String.t() | nil,
          min_tier: atom(),
          categories: [atom()] | nil,
          include_affected: boolean()
        }

  @doc """
  The user ids to push `alert` to at `tier`. Never raises: on a failed read it
  falls back to admins only — an alert must still reach someone.
  """
  @spec user_ids_for(map(), :page | :notify) :: [String.t()]
  def user_ids_for(alert, tier) do
    links = read!(Ash.Query.filter(AlertAffectedProject, alert_id == ^alert.id))
    via = Map.new(links, &{&1.project_id, &1.via})
    project_ids = Map.keys(via)

    admins = read!(Ash.Query.filter(User, platform_role == :admin and status == :active))

    members =
      if project_ids == [],
        do: [],
        else: read!(Ash.Query.filter(ProjectMembership, project_id in ^project_ids and role != :viewer))

    candidates = candidates(admins, members, via)
    user_ids = Enum.map(candidates, & &1.user_id)

    prefs =
      if user_ids == [],
        do: [],
        else: read!(Ash.Query.filter(NotificationPreference, user_id in ^user_ids))

    decide(candidates, Enum.group_by(prefs, & &1.user_id), alert, tier)
  rescue
    e ->
      Logger.warning("Notifications.Audience: falling back to admins for #{alert.id}: #{Exception.message(e)}")

      admin_ids()
  end

  @doc """
  B-3024: the users allowed to be told an approval about `project_id` changed.

  Same rule as the B-2317 push audience — active admins always, plus the
  non-viewer members of the affected project — but WITHOUT applying alert
  notification preferences (those are about alerts, not approval cards).
  A `nil` project (a forge gate card, a host/fleet action) is admin-only.
  Never raises: a failed read falls back to admins so an approval card
  invalidation still reaches an operator.
  """
  @spec user_ids_for_approval(String.t() | nil) :: [String.t()]
  def user_ids_for_approval(project_id) do
    admins = read!(Ash.Query.filter(User, platform_role == :admin and status == :active))
    admin_ids = Enum.map(admins, & &1.id)

    member_ids =
      if is_nil(project_id) do
        []
      else
        ProjectMembership
        |> Ash.Query.filter(project_id == ^project_id and role != :viewer)
        |> read!()
        |> Enum.map(& &1.user_id)
      end

    Enum.uniq(admin_ids ++ member_ids)
  rescue
    e ->
      Logger.warning("Notifications.Audience: approval audience fallback to admins: #{Exception.message(e)}")

      admin_ids()
  end

  @doc """
  B-3024: broadcast an approvals invalidation with its audience resolved
  HERE, in the writing process. The notifier is a long-lived node process
  with no Ecto sandbox ownership, so it must never read the DB itself.
  """
  @spec broadcast_approval(String.t() | nil, map()) :: :ok
  def broadcast_approval(project_id, extra \\ %{}) do
    extra = Map.new(extra)

    OpsCenter.PubSub.Broadcaster.broadcast(
      :approvals,
      Map.merge(extra, %{project_id: project_id, user_ids: user_ids_for_approval(project_id)})
    )
  end

  @doc """
  B-3024: which project an agent-authored approval is about, or `nil`.

  Proposals have no project relationship, so derive it from the scope tag
  (`"project:<slug>"`) or from `tool_args` (`project_id` / `project_slug`).
  Best-effort and never raises: a proposal we cannot scope is admin-only.
  """
  @spec project_id_for_proposal(map()) :: String.t() | nil
  def project_id_for_proposal(proposal) when is_map(proposal) do
    args = Map.get(proposal, :tool_args) || Map.get(proposal, "tool_args") || %{}
    scope = Map.get(proposal, :scope_key) || Map.get(proposal, "scope_key")

    cond do
      is_binary(args["project_id"]) ->
        args["project_id"]

      is_binary(args["project_slug"]) ->
        id_for_slug(args["project_slug"])

      is_binary(scope) and String.starts_with?(scope, "project:") ->
        id_for_slug(String.slice(scope, byte_size("project:")..-1//1))

      true ->
        nil
    end
  rescue
    _ -> nil
  end

  def project_id_for_proposal(_), do: nil

  defp id_for_slug(slug) do
    case Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one(authorize?: false) do
      {:ok, %Project{} = project} -> project.id
      _ -> nil
    end
  end

  @doc false
  @spec candidates([map()], [map()], %{String.t() => atom()}) :: [candidate()]
  def candidates(admins, memberships, via) do
    member_rows =
      memberships
      |> Enum.group_by(& &1.user_id)
      |> Map.new(fn {uid, ms} ->
        {uid, Map.new(ms, &{&1.project_id, Map.fetch!(via, &1.project_id)})}
      end)

    admin_ids = MapSet.new(admins, & &1.id)

    (Enum.map(admins, & &1.id) ++ Map.keys(member_rows))
    |> Enum.uniq()
    |> Enum.map(fn uid ->
      %{user_id: uid, admin?: MapSet.member?(admin_ids, uid), via: Map.get(member_rows, uid, %{})}
    end)
  end

  @doc """
  Pure decision. `prefs_by_user` maps user id → that user's preference rows.
  """
  @spec decide([candidate()], %{String.t() => [pref()]}, map(), :page | :notify) :: [String.t()]
  def decide(candidates, prefs_by_user, alert, tier) do
    candidates
    |> Enum.filter(&wants?(&1, Map.get(prefs_by_user, &1.user_id, []), alert, tier))
    |> Enum.map(& &1.user_id)
  end

  defp wants?(c, prefs, alert, tier) do
    pref = effective_pref(c, prefs, alert)
    direct? = c.admin? or Enum.any?(c.via, fn {_p, v} -> v in [:owner, :shared] end)
    affected_only? = not direct? and map_size(c.via) > 0

    (direct? or (affected_only? and pref.include_affected)) and
      Map.fetch!(@tier_rank, tier) >= Map.fetch!(@tier_rank, pref.min_tier) and
      (is_nil(pref.categories) or alert.category in pref.categories)
  end

  # A row for one of the alert's projects beats the default row beats nothing.
  defp effective_pref(c, prefs, alert) do
    project_row =
      Enum.find(
        prefs,
        &(not is_nil(&1.project_id) and &1.project_id in [alert.project_id | Map.keys(c.via)])
      )

    project_row || Enum.find(prefs, &is_nil(&1.project_id)) || default(c)
  end

  # Admins keep today's behaviour (everything that pages or notifies, host
  # alerts included); members get their projects' own alerts.
  defp default(%{admin?: true}), do: %{min_tier: :notify, categories: nil, include_affected: true}
  defp default(_), do: %{min_tier: :notify, categories: nil, include_affected: false}

  defp admin_ids do
    User |> Ash.Query.filter(platform_role == :admin) |> read!() |> Enum.map(& &1.id)
  rescue
    _ -> []
  end

  defp read!(query), do: Ash.read!(query, authorize?: false)
end

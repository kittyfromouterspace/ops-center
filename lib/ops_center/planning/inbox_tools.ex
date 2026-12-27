defmodule OpsCenter.Planning.InboxTools do
  @moduledoc """
  The run functions of the inbox MCP tools (B-5424).

  Each one calls the `BacklogItem` action with the caller as actor, so the
  policies of B-5422 and B-5423 decide, and answers with the compact row of
  `SummaryPage` (never the body). Reading goes through
  `OpsCenter.Planning.Inbox`.
  """

  alias Ash.Error.Action.InvalidArgument
  alias OpsCenter.Access
  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Planning.Assignment
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox
  alias OpsCenter.Planning.SummaryPage
  alias OpsCenter.Planning.TicketOwner

  require Ash.Query

  @agent_window_days 30

  @doc "my_inbox: the assigned tickets as a page, plus the open questions and the counts."
  def my_inbox(args, actor) do
    facets = Map.take(args, [:agent, :state, :project])
    waiting = Inbox.waiting(actor, Map.to_list(facets))
    asked = waiting.assigned |> Enum.filter(& &1.question_waiting) |> MapSet.new(& &1.number)

    with {:ok, page} <- SummaryPage.page(BacklogItem, :inbox, compact(facets), args, actor) do
      rows =
        Enum.map(
          page["rows"],
          &Map.put(&1, "question_waiting", MapSet.member?(asked, &1["number"]))
        )

      {:ok,
       page
       |> Map.put("rows", rows)
       |> Map.put("questions", Enum.map(waiting.questions, &question/1))
       |> Map.put("counts", stringify(Inbox.counts(actor)))}
    end
  end

  @doc "my_sent: open tickets the caller requested."
  def my_sent(args, actor), do: SummaryPage.page(BacklogItem, :sent, %{}, args, actor)

  @doc "list_unowned_backlog: declined, or unassigned and waiting for triage."
  def unowned(args, actor), do: SummaryPage.page(BacklogItem, :unowned, %{}, args, actor)

  @doc "send_ticket."
  def send_ticket(args, actor) do
    input = args |> Map.take([:title, :body, :project, :to, :to_agent]) |> compact()

    with {:ok, item} <- BacklogItem.submit(input, actor: actor), do: row(item)
  end

  @doc "assign_backlog_item."
  def assign(args, actor) do
    with_ticket(args.number, actor, fn item ->
      BacklogItem.assign(item, args.to, compact(Map.take(args, [:to_agent, :note])), actor: actor)
    end)
  end

  @doc "unassign_backlog_item."
  def unassign(args, actor) do
    with_ticket(
      args.number,
      actor,
      &BacklogItem.unassign(&1, compact(Map.take(args, [:note])), actor: actor)
    )
  end

  @doc "accept_assignment."
  def accept(args, actor) do
    with_ticket(args.number, actor, fn item ->
      BacklogItem.accept_assignment(item, compact(Map.take(args, [:impact, :complexity])), actor: actor)
    end)
  end

  @doc "decline_assignment."
  def decline(args, actor) do
    with_ticket(
      args.number,
      actor,
      &BacklogItem.decline_assignment(&1, args.reason, %{}, actor: actor)
    )
  end

  @doc "withdraw_ticket."
  def withdraw(args, actor) do
    with_ticket(
      args.number,
      actor,
      &BacklogItem.withdraw(&1, compact(Map.take(args, [:reason])), actor: actor)
    )
  end

  @doc "set_ticket_owner: admin only (the Project policy decides)."
  def set_ticket_owner(args, actor) do
    case TicketOwner.set(args.project, args[:email], actor) do
      {:ok, project} ->
        {:ok, %{"project" => project.slug, "ticket_owner" => label(project.ticket_owner_id)}}

      {:error, message} when is_binary(message) ->
        {:error, tool_error(:project, message)}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  list_assignees: who the caller may assign a ticket of mission `project` to.
  The members of that mission and the platform admins, nobody else. A mission
  the caller cannot see and one that does not exist are refused alike.
  """
  def assignees(%{project: slug}, actor) do
    with true <- Access.project_access?(actor, slug),
         # authz: project_access? above is the decision.
         {:ok, %Project{} = project} <-
           Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %{"project" => slug, "people" => people(project)}}
    else
      _ -> {:error, tool_error(:project, "No mission #{slug} that you can see.")}
    end
  end

  @doc """
  The `assignee` facet of the listings as read arguments: `me`, an e-mail
  address, or `none`. An address that matches nobody matches no ticket.
  """
  def assignee_facet(nil, _actor), do: %{}
  def assignee_facet("none", _actor), do: %{unassigned: true}
  def assignee_facet("me", %{id: id}) when is_binary(id), do: %{assignee_id: id}

  def assignee_facet(address, _actor) when is_binary(address) do
    # authz: a lookup by address; the rows it leads to are read as the actor.
    case User
         |> Ash.Query.filter(email == ^String.trim(address))
         |> Ash.read_one(authorize?: false) do
      {:ok, %{id: id}} -> %{assignee_id: id}
      _ -> %{assignee_id: Ash.UUID.generate()}
    end
  end

  defp people(project) do
    # authz: the caller may see this mission; its members are what they asked for.
    members =
      ProjectMembership
      |> Ash.Query.filter(project_id == ^project.id and user.status == :active)
      |> Ash.Query.load(:user)
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.user_id, {&1.user, to_string(&1.role)}})

    admins =
      Assignment.query()
      |> Ash.Query.filter(platform_role == :admin)
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.id, {&1, "platform admin"}})

    everyone = Map.merge(admins, members)
    agents = recent_agents(Map.keys(everyone))

    everyone
    |> Enum.map(fn {id, {user, role}} ->
      %{
        "label" => to_string(user.email),
        "role" => role,
        "agents" => Map.get(agents, id, []),
        "ticket_owner" => project.ticket_owner_id == id
      }
    end)
    |> Enum.sort_by(& &1["label"])
  end

  # Agent names these people claimed with lately: the only place a name exists.
  defp recent_agents(user_ids) do
    since = DateTime.shift(DateTime.utc_now(), day: -@agent_window_days)

    BacklogClaim
    |> Ash.Query.filter(actor_id in ^user_ids and renewed_at > ^since)
    |> Ash.Query.select([:actor_id, :agent])
    |> Ash.read!(authorize?: false)
    |> Enum.group_by(& &1.actor_id, & &1.agent)
    |> Map.new(fn {id, names} -> {id, names |> Enum.uniq() |> Enum.sort()} end)
  end

  # The caller reaches the ticket through the read policy; one they may not
  # read answers like a number that does not exist.
  defp with_ticket(number, actor, fun) do
    case BacklogItem.by_number(number, actor: actor, not_found_error?: false) do
      {:ok, %BacklogItem{} = item} ->
        with {:ok, updated} <- fun.(item), do: row(updated)

      _ ->
        {:error, tool_error(:number, "no backlog item #{number}")}
    end
  end

  defp row(item) do
    # authz: the caller just read or wrote this ticket.
    {:ok, loaded} = BacklogItem.by_number(item.number, authorize?: false)
    {:ok, SummaryPage.summarise(loaded)}
  end

  defp question(q) do
    %{
      "number" => q.item_number,
      "title" => q.item_title,
      "question" => q.summary,
      "asked_by" => q.actor_email && to_string(q.actor_email),
      "asked_at" => DateTime.to_iso8601(q.inserted_at)
    }
  end

  defp label(nil), do: nil

  defp label(user_id) do
    case Ash.get(User, user_id, authorize?: false, not_found_error?: false) do
      {:ok, %{email: email}} -> to_string(email)
      _ -> nil
    end
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp tool_error(field, message), do: InvalidArgument.exception(field: field, message: message)
end

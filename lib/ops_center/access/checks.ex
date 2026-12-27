defmodule OpsCenter.Access.Checks do
  @moduledoc "B-4846: policy checks over `OpsCenter.Access` for generic actions."

  alias Ash.Policy.SimpleCheck

  defmodule MemoryAccess do
    @moduledoc "search reads, remember/stage write — see `OpsCenter.Access.memory_read?/2`."
    use SimpleCheck

    @impl true
    def describe(_), do: "actor may access the addressed memory scope"

    @impl true
    def match?(actor, %{subject: %Ash.ActionInput{action: %{name: name}, arguments: args}}, _) do
      address = to_string(Map.get(args, :project) || "")

      case name do
        :search -> OpsCenter.Access.memory_read?(actor, address)
        _ -> OpsCenter.Access.memory_write?(actor, address)
      end
    end

    def match?(_, _, _), do: false
  end

  defmodule FleetOperator do
    @moduledoc "Platform admin, or a :user when USER_ROLE_SCOPE=fleet."
    use SimpleCheck

    @impl true
    def describe(_), do: "actor is a fleet operator"

    @impl true
    def match?(actor, _, _), do: OpsCenter.Access.fleet_operator?(actor)
  end

  defmodule BacklogStaff do
    @moduledoc "B-5423: admin, platform user or agent key. See `OpsCenter.Access.backlog_staff?/1`."
    use SimpleCheck

    @impl true
    def describe(_), do: "actor may read the whole backlog"

    @impl true
    def match?(actor, _, _), do: OpsCenter.Access.backlog_staff?(actor)
  end

  defmodule MissionContributor do
    @moduledoc """
    B-5423: the actor may send a ticket to the mission the action names. See
    `OpsCenter.Access.mission_contributor?/2`.

    With no mission named it is true: the action requires one and refuses the
    call itself, and AshAi builds the tool list with an empty input, so a
    false here would hide `send_ticket` from the members it is for.
    """
    use SimpleCheck

    @impl true
    def describe(_), do: "actor may send a ticket to the named mission"

    @impl true
    def match?(actor, %{subject: %Ash.Changeset{} = changeset}, _), do: check(actor, changeset)
    def match?(actor, %{changeset: %Ash.Changeset{} = changeset}, _), do: check(actor, changeset)
    def match?(_, _, _), do: false

    defp check(actor, changeset) do
      case Ash.Changeset.get_argument(changeset, :project) do
        nil -> true
        slug -> OpsCenter.Access.mission_contributor?(actor, slug)
      end
    end
  end

  defmodule ProjectArgAccess do
    @moduledoc "The action names a `project` the actor may access (an omitted project means every project)."
    use SimpleCheck

    @impl true
    def describe(_), do: "actor may access the named project"

    @impl true
    def match?(actor, %{subject: %Ash.ActionInput{arguments: args}}, _) do
      OpsCenter.Access.project_access?(actor, Map.get(args, :project))
    end

    def match?(_, _, _), do: false
  end

  defmodule ProjectLogAccess do
    @moduledoc """
    A non-operator may read only its member project's app logs: a `project`
    it can access, no `server`/`unit` (host logs), and a `filter` that cannot
    break out of the parenthesised AND (no parentheses, no pipes).
    """
    use SimpleCheck

    @impl true
    def describe(_), do: "actor may read this project's logs"

    @impl true
    def match?(actor, %{subject: %Ash.ActionInput{arguments: args}}, _) do
      blank?(Map.get(args, :server)) and blank?(Map.get(args, :unit)) and
        safe_filter?(Map.get(args, :filter)) and
        OpsCenter.Access.project_access?(actor, Map.get(args, :project)) and
        environment_member_access?(actor, args)
    end

    def match?(_, _, _), do: false

    # B-64: `environment` reads another member of the project's test/live
    # pair; the actor must be able to access that member too. A resolution
    # error is allowed through: the action answers it as text, reading nothing.
    defp environment_member_access?(actor, args) do
      case Map.get(args, :environment) do
        env when env in [nil, ""] ->
          true

        env ->
          case OpsCenter.Domain.FleetStatus.resolve_log_environment(Map.get(args, :project), env) do
            {:ok, [project: member]} -> OpsCenter.Access.project_access?(actor, member)
            {:ok, _} -> false
            {:error, _} -> true
          end
      end
    end

    defp blank?(v), do: v in [nil, ""]

    defp safe_filter?(nil), do: true
    defp safe_filter?(f) when is_binary(f), do: not String.contains?(f, ["(", ")", "|"])
    defp safe_filter?(_), do: false
  end

  defmodule ProjectManagerArg do
    @moduledoc """
    B-67: the actor manages the project the action names: a platform admin,
    or a member with role `owner` or `admin` (the Project update policy and
    the mission page's `can_manage`). Without a named project it is false, so
    an operator write tool gated by it still refuses a plain user when the
    tool list is built (AshAi checks with an empty input): such a tool is
    listed only for admins; owners use the mission page.
    """
    use SimpleCheck

    require Ash.Query

    @impl true
    def describe(_), do: "actor is a platform admin or an owner/admin member of the named project"

    @impl true
    def match?(actor, %{subject: %Ash.ActionInput{arguments: args}}, _) do
      manager?(actor, Map.get(args, :project))
    end

    def match?(_, _, _), do: false

    defp manager?(%{platform_role: :admin}, _slug), do: true

    defp manager?(%{id: actor_id}, slug) when is_binary(actor_id) and is_binary(slug) and slug != "" do
      OpsCenter.Domain.ProjectMembership
      |> Ash.Query.filter(user_id == ^actor_id and project.slug == ^slug and role in [:owner, :admin])
      # authz: this IS the authorization decision, over the actor's own memberships
      |> Ash.exists?(authorize?: false)
    end

    defp manager?(_actor, _slug), do: false
  end

  defmodule ChangingAnyAttribute do
    @moduledoc "True when the changeset changes ANY of `attributes` (Ash's built-in needs all)."
    use SimpleCheck

    @impl true
    def describe(opts), do: "changing any of #{inspect(opts[:attributes])}"

    @impl true
    def match?(_actor, %{changeset: %Ash.Changeset{} = cs}, opts) do
      Enum.any?(opts[:attributes], &Ash.Changeset.changing_attribute?(cs, &1))
    end

    def match?(_, _, _), do: false
  end
end

defmodule OpsCenter.Domain.AlertClaim do
  @moduledoc """
  An agent (or human) working a batch of alerts: one `{project, category}`
  (B-2318).

  "other_app has three new library versions" is three `dependencies`
  alerts that one upgrade PR fixes. The batch is the unit of work, so the claim
  is on the batch, not on single alerts — an alert that arrives while the claim
  is held belongs to it too (and is flagged `arrived_after_claim` so the agent
  can fold it in or leave it).

  Same contract as `OpsCenter.Planning.BacklogClaim` (B-725):

    * an **advisory lease**, never a lock — a second claimant succeeds and gets
      `forked: true` plus the other claimants;
    * leases expire (default 12 h); re-claiming from the same `{agent, host}`
      renews in place;
    * `{project, category, agent, host}` is the natural key.

  While a live claim exists, the batch's alerts stay on the board but do **not
  notify** (`Monitoring.maybe_notify`): somebody is already on it, and pinging
  humans about work in progress is the noise this epic exists to remove. Expiry
  or release restores normal notification without any cleanup step.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.Project
  alias OpsCenter.Monitoring.Category

  require Ash.Query

  @default_lease_hours 12
  @max_lease_hours 168

  postgres do
    table "alert_claims"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :delete
    end
  end

  code_interface do
    define :live
  end

  actions do
    defaults [:read]

    read :live do
      description "Live alert-batch claims (unreleased, unexpired), newest first."

      argument :project, :string, allow_nil?: true, description: "Project slug."

      argument :category, :atom,
        allow_nil?: true,
        constraints: [one_of: Category.all()]

      filter expr(
               is_nil(released_at) and expires_at > now() and
                 (is_nil(^arg(:project)) or project.slug == ^arg(:project)) and
                 (is_nil(^arg(:category)) or category == ^arg(:category))
             )

      prepare build(sort: [renewed_at: :desc], load: [:project_slug])
    end

    create :open do
      upsert? true
      upsert_identity :unique_claimant

      upsert_fields [
        :actor_id,
        :actor_label,
        :branch,
        :note,
        :renewed_at,
        :expires_at,
        :released_at
      ]

      accept [
        :project_id,
        :category,
        :agent,
        :host,
        :claimant,
        :actor_id,
        :actor_label,
        :branch,
        :note,
        :claimed_at,
        :renewed_at,
        :expires_at,
        :released_at
      ]
    end

    update :close do
      accept [:note]
      change set_attribute(:released_at, &DateTime.utc_now/0)
    end

    action :work_batch, :map do
      description """
      One unit of agent work: every OPEN alert a project OWNS in one category,
      with the metadata needed to fix them (package, versions, advisory ids, …),
      plus who has claimed the batch. Use it instead of paging `active_alerts`.
      Returns {project, category, alerts, claims, claimed}. Each alert carries
      `arrived_after_claim` — true when it fired after the oldest live claim, so
      the claimant can decide whether to fold it into the work in progress.
      """

      argument :project, :string,
        allow_nil?: false,
        description: "Project slug, e.g. \"other_app\"."

      argument :category, :atom,
        allow_nil?: false,
        constraints: [one_of: Category.all()],
        description: "e.g. dependencies"

      run fn input, ctx -> do_work_batch(input.arguments, ctx.actor) end
    end

    action :claim_batch, :map do
      description """
      Claim a {project, category} alert batch so other agents and humans can see
      you are working it — and so its alerts stop NOTIFYING while you hold it
      (they stay on the board). Advisory lease, never refused: a second claimant
      succeeds with forked=true and the other claimants — read that before
      duplicating work. Re-claiming from the same agent+host renews. Returns the
      claim verdict AND the batch (same shape as `alert_work_batch`).
      """

      argument :project, :string, allow_nil?: false
      argument :category, :atom, allow_nil?: false, constraints: [one_of: Category.all()]

      argument :agent, :string,
        allow_nil?: false,
        description: ~s(e.g. "coding_agent" | "claude_code" | "human")

      argument :host, :string,
        allow_nil?: false,
        description: "Where the work happens (hostname)."

      argument :branch, :string, allow_nil?: true
      argument :note, :string, allow_nil?: true

      argument :lease_hours, :integer,
        allow_nil?: true,
        constraints: [min: 1, max: @max_lease_hours],
        description: "Default #{@default_lease_hours}, max #{@max_lease_hours}. Re-claim to renew."

      run fn input, ctx -> do_claim(input.arguments, ctx.actor) end
    end

    action :release_batch, :map do
      description """
      Release your claim on a {project, category} batch (done, handed over, or
      gave up). Notifications for the batch resume — any alert still open after
      your fix will speak again. Identify the claim by {project, category, agent,
      host}. Returns {status, claimant, remaining_claimants, still_open}.
      """

      argument :project, :string, allow_nil?: false
      argument :category, :atom, allow_nil?: false, constraints: [one_of: Category.all()]
      argument :agent, :string, allow_nil?: false
      argument :host, :string, allow_nil?: false
      argument :note, :string, allow_nil?: true

      run fn input, ctx -> do_release(input.arguments, ctx.actor) end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    # Claiming is a report about the caller's own work (like BacklogClaim): any
    # identity may do it. The batch read inside still runs as the caller, so a
    # mission_user only ever sees alerts of its own projects.
    policy action_type(:action) do
      authorize_if actor_present()
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :category, :atom do
      constraints one_of: Category.all()
      allow_nil? false
      public? true
    end

    attribute :agent, :string, allow_nil?: false, public?: true
    attribute :host, :string, allow_nil?: false, public?: true

    # "agent@host", persisted so a listing names claimants without joins.
    attribute :claimant, :string, allow_nil?: false, public?: true

    attribute :actor_id, :uuid, public?: true
    attribute :actor_label, :string, public?: true
    attribute :branch, :string, public?: true
    attribute :note, :string, public?: true

    attribute :claimed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :renewed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :released_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  relationships do
    belongs_to :project, Project do
      allow_nil? false
      public? true
    end
  end

  aggregates do
    first :project_slug, :project, :slug do
      public? true
    end
  end

  identities do
    identity :unique_claimant, [:project_id, :category, :agent, :host]
  end

  # --- silence ----------------------------------------------------------------

  @doc """
  Is this `{project_id, category}` batch claimed right now? Read by the notify
  path. `false` on any error — a broken lookup must never silence an alert.
  """
  @spec claimed?(String.t() | nil, atom() | nil) :: boolean()
  def claimed?(nil, _category), do: false
  def claimed?(_project_id, nil), do: false

  def claimed?(project_id, category) do
    now = DateTime.utc_now()

    __MODULE__
    |> Ash.Query.filter(
      project_id == ^project_id and category == ^category and is_nil(released_at) and
        expires_at > ^now
    )
    |> Ash.exists?(authorize?: false)
  rescue
    _ -> false
  end

  # --- work_batch ---------------------------------------------------------------

  defp do_work_batch(args, actor) do
    with {:ok, project} <- fetch_project(args.project, actor) do
      {:ok, batch(project, args.category, actor)}
    end
  end

  defp batch(project, category, actor) do
    claims = live_claims(project.id, category)
    since = claims |> Enum.map(& &1.claimed_at) |> Enum.min(DateTime, fn -> nil end)

    alerts =
      Alert
      |> Ash.Query.for_read(:open, %{project: project.slug, owned_only: true, category: category}, actor: actor)
      |> Ash.read!()
      |> Enum.map(&alert_row(&1, since))

    %{
      "project" => project.slug,
      "category" => to_string(category),
      "alerts" => alerts,
      "claims" => Enum.map(claims, &describe_claim/1),
      "claimed" => claims != []
    }
  end

  defp alert_row(a, claimed_since) do
    %{
      "id" => a.id,
      "alert_type" => to_string(a.alert_type),
      "service_name" => a.service_name,
      "severity" => to_string(a.severity),
      "status" => to_string(a.status),
      "message" => a.message,
      "first_failed_at" => a.first_failed_at && DateTime.to_iso8601(a.first_failed_at),
      "arrived_after_claim" =>
        match?(%DateTime{}, claimed_since) and match?(%DateTime{}, a.first_failed_at) and
          DateTime.after?(a.first_failed_at, claimed_since),
      "metadata" => a.metadata
    }
  end

  # --- claim / release ------------------------------------------------------------

  defp do_claim(args, actor) do
    with {:ok, project} <- fetch_project(args.project, actor) do
      claimant = "#{args.agent}@#{args.host}"
      existing = existing_claim(project.id, args.category, args.agent, args.host)
      others = Enum.reject(live_claims(project.id, args.category), &(&1.claimant == claimant))
      now = DateTime.utc_now()

      __MODULE__
      |> Ash.Changeset.for_create(
        :open,
        %{
          project_id: project.id,
          category: args.category,
          agent: args.agent,
          host: args.host,
          claimant: claimant,
          actor_id: actor_id(actor),
          actor_label: actor_label(actor),
          branch: args[:branch],
          note: args[:note],
          claimed_at: (existing && is_nil(existing.released_at) && existing.claimed_at) || now,
          renewed_at: now,
          expires_at: DateTime.shift(now, hour: args[:lease_hours] || @default_lease_hours),
          released_at: nil
        },
        authorize?: false
      )
      |> Ash.create()
      |> case do
        {:ok, claim} ->
          {:ok,
           %{
             "status" => "ok",
             "claimant" => claim.claimant,
             "expires_at" => DateTime.to_iso8601(claim.expires_at),
             "forked" => others != [],
             "other_claimants" => Enum.map(others, &describe_claim/1),
             "advice" => fork_advice(others),
             "batch" => batch(project, args.category, actor)
           }}

        {:error, error} ->
          {:error, tool_error(:project, "could not claim: #{Exception.message(error)}")}
      end
    end
  end

  defp do_release(args, actor) do
    with {:ok, project} <- fetch_project(args.project, actor),
         {:ok, claim} <- fetch_live_claim(project, args) do
      {:ok, released} =
        claim
        |> Ash.Changeset.for_update(:close, %{note: args[:note] || claim.note}, authorize?: false)
        |> Ash.update()

      remaining = live_claims(project.id, args.category)

      {:ok,
       %{
         "status" => "ok",
         "claimant" => released.claimant,
         "remaining_claimants" => Enum.map(remaining, & &1.claimant),
         "still_open" => length(batch(project, args.category, actor)["alerts"])
       }}
    end
  end

  defp fork_advice([]), do: "You are the only live claimant."

  defp fork_advice(others) do
    "FORKED — #{length(others)} other live claim(s) on this batch. The claim stands, but check with " <>
      Enum.map_join(others, "; ", & &1.claimant) <> " before duplicating the work."
  end

  # --- helpers ----------------------------------------------------------------------

  # Resolved AS THE CALLER, so a project the caller cannot see reads as unknown.
  defp fetch_project(slug, actor) do
    case Project.by_slug(slug, actor: actor) do
      {:ok, %Project{} = project} -> {:ok, project}
      _ -> {:error, tool_error(:project, "no project #{inspect(slug)} visible to you")}
    end
  end

  defp live_claims(project_id, category) do
    now = DateTime.utc_now()

    __MODULE__
    |> Ash.Query.filter(
      project_id == ^project_id and category == ^category and is_nil(released_at) and
        expires_at > ^now
    )
    |> Ash.Query.sort(renewed_at: :desc)
    |> Ash.read!(authorize?: false)
  end

  defp existing_claim(project_id, category, agent, host) do
    __MODULE__
    |> Ash.Query.filter(project_id == ^project_id and category == ^category and agent == ^agent and host == ^host)
    |> Ash.read_one!(authorize?: false)
  end

  defp fetch_live_claim(project, args) do
    case existing_claim(project.id, args.category, args.agent, args.host) do
      %{released_at: nil} = claim ->
        {:ok, claim}

      _ ->
        {:error,
         tool_error(
           :agent,
           "no live claim on #{project.slug}/#{args.category} for #{args.agent}@#{args.host}"
         )}
    end
  end

  defp describe_claim(c) do
    %{
      "claimant" => c.claimant,
      "actor" => c.actor_label,
      "branch" => c.branch,
      "note" => c.note,
      "since" => DateTime.to_iso8601(c.claimed_at),
      "expires_at" => DateTime.to_iso8601(c.expires_at)
    }
  end

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: nil

  defp actor_label(%{email: email}) when not is_nil(email), do: to_string(email)
  defp actor_label(_), do: nil

  # InvalidArgument renders as a readable MCP error (a bare string does not).
  defp tool_error(field, message), do: Ash.Error.Action.InvalidArgument.exception(field: field, message: message)
end

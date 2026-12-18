defmodule OpsCenter.Insight.Dispositions do
  @moduledoc """
  B-2482: the server side of `record_disposition` — the evidence decides.

  A verdict is accepted only when what it cites is in the situation's own
  evidence bundle (`Queries.get_situation/2`):

    * every `cited_signal_ids` entry is the id of a signal in `members` or
      `recent_changes` — at least one is required;
    * `root_entity` is one of the situation's `entities`, `root_entities` or
      graph `neighbourhood`.

  The coding-agent side validates the same thing before it calls (B-2482
  `the coding-agent service`); this is the re-check that does not trust the caller.

  Effect: an append-only `SituationDisposition` row always. Then
    * mode `:shadow` (default) → `Situation.shadow_disposition`, status untouched;
    * mode `:live` → `Situation.disposition` and the status moves —
      `true_positive` → `:investigating`, every other verdict → `:dismissed`.
      Admin actors only (`check_mode/2`).

  The verdict row and the situation update run in one transaction.

  Situations are shadow output either way: no mode touches an alert, a
  notification, routing or approval.
  """

  alias Ash.Error.Action.InvalidArgument
  alias OpsCenter.Insight.Queries
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition

  @doc "Validate and record one verdict. `args` are the action arguments."
  @spec record(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def record(args, actor, opts \\ []) do
    mode = Map.get(args, :mode) || :shadow
    cited = Map.get(args, :cited_signal_ids) || []

    with :ok <- check_mode(mode, actor),
         {:ok, bundle} <- bundle(args.situation_id, opts),
         :ok <- check_citations(cited, bundle),
         :ok <- check_root(args.root_entity, bundle),
         {:ok, situation} <- Ash.get(Situation, args.situation_id, authorize?: false),
         {:ok, {row, updated}} <- write_and_apply(situation, args, mode, cited, actor, opts) do
      {:ok,
       %{
         disposition_id: row.id,
         situation_id: updated.id,
         verdict: row.verdict,
         mode: row.mode,
         status: updated.status,
         disposition: updated.disposition,
         shadow_disposition: updated.shadow_disposition
       }}
    end
  end

  @doc """
  B-2620: the owner's one-click LIVE verdict from Mission Control or the phone.

  A human doesn't cite signals, but the verdict still has to be reproducible,
  so this cites the situation's current member signals itself and roots on its
  first root entity. Everything else is `record/3` unchanged: admin-only
  (`check_mode/2`), same citation and root checks, same live semantics
  (`true_positive` → investigating, anything else → dismissed).
  """
  @spec record_owner(String.t(), atom() | String.t(), String.t() | nil, term(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def record_owner(situation_id, verdict, note, actor, opts \\ []) do
    with {:ok, verdict} <- cast_verdict(verdict),
         :ok <- check_mode(:live, actor),
         {:ok, bundle} <- bundle(situation_id, opts),
         [_ | _] = cited <- Enum.map(bundle.members ++ bundle.recent_changes, & &1.id),
         [root | _] <- bundle.root_entities ++ bundle.entities do
      record(
        %{
          situation_id: situation_id,
          verdict: verdict,
          root_entity: root,
          cited_signal_ids: cited,
          note: blank_to_nil(note),
          mode: :live
        },
        actor,
        opts
      )
    else
      [] -> invalid(:situation_id, "this situation has no member signals or entities to cite")
      {:error, _} = err -> err
    end
  end

  defp cast_verdict(v) when is_atom(v) and not is_nil(v) do
    if v in SituationDisposition.verdicts(),
      do: {:ok, v},
      else: invalid(:verdict, "unknown verdict #{v}")
  end

  defp cast_verdict(v) when is_binary(v) do
    case Enum.find(SituationDisposition.verdicts(), &(to_string(&1) == v)) do
      nil -> invalid(:verdict, "unknown verdict #{v}")
      atom -> {:ok, atom}
    end
  end

  defp cast_verdict(_), do: invalid(:verdict, "a verdict is required")

  defp blank_to_nil(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: String.trim(s))

  defp blank_to_nil(_), do: nil

  defp bundle(id, opts) do
    case Queries.get_situation(id, opts) do
      {:ok, bundle} -> {:ok, bundle}
      {:error, :not_found} -> invalid(:situation_id, "no situation #{id}")
      {:error, _} = err -> err
    end
  end

  @doc false
  def check_citations([], _bundle),
    do: invalid(:cited_signal_ids, "cite at least one signal from the situation's members or recent_changes")

  def check_citations(cited, bundle) do
    allowed = MapSet.new(Enum.map(bundle.members ++ bundle.recent_changes, &to_string(&1.id)))

    case Enum.reject(cited, &MapSet.member?(allowed, to_string(&1))) do
      [] ->
        :ok

      unknown ->
        invalid(
          :cited_signal_ids,
          "not in this situation's members or recent_changes: #{Enum.join(unknown, ", ")}"
        )
    end
  end

  @doc false
  def check_root(root, bundle) do
    allowed = bundle.entities ++ bundle.root_entities ++ bundle.neighbourhood

    if root in allowed,
      do: :ok,
      else:
        invalid(
          :root_entity,
          "#{root} is not one of this situation's entities or graph neighbours"
        )
  end

  @doc """
  A LIVE verdict moves a situation's status (dismissed / investigating).

  Who may record one:

    * an admin actor (B-2620, unchanged) — the owner;
    * the SAGE agent identity (B-2752): the owner waived the 2-week soak
      after the shadow data showed zero false negatives, so the allowlisted
      agent key writes live verdicts — with the agent-`known` semantics
      (keeps the situation, never dismisses — see apply_verdict/4).

  Shadow verdicts remain open to any authenticated actor (other agent keys
  are deliberately non-admin and stay shadow-only).
  """
  def check_mode(:live, %{platform_role: :admin}), do: :ok

  def check_mode(:live, %{platform_role: :user} = actor) do
    if Map.get(actor, :email) in sage_actors() do
      :ok
    else
      invalid(:mode, ~s(mode "live" needs an admin actor; record it as "shadow"))
    end
  end

  def check_mode(:live, _actor), do: invalid(:mode, ~s(mode "live" needs an admin actor; record it as "shadow"))

  def check_mode(_shadow, _actor), do: :ok

  # B-4729 scrub: no baked-in actor addresses — installs opt in via config.
  defp sage_actors, do: Application.get_env(:ops_center, :sage_disposition_actors, [])

  # The verdict row and the situation update land together or not at all: a
  # history row whose verdict never reached the situation (or the reverse) is
  # the half-write the #291 review named.
  # `opts[:apply_verdict]` is injectable so a test can fail the second step.
  defp write_and_apply(situation, args, mode, cited, actor, opts) do
    apply_fun = Keyword.get(opts, :apply_verdict, &apply_verdict/4)

    OpsCenter.Repo.transaction(fn ->
      with {:ok, row} <- write(situation, args, mode, cited, actor),
           {:ok, updated} <- apply_fun.(situation, args.verdict, mode, actor) do
        {row, updated}
      else
        {:error, reason} -> OpsCenter.Repo.rollback(reason)
      end
    end)
  end

  defp write(situation, args, mode, cited, actor) do
    SituationDisposition.create(
      %{
        situation_id: situation.id,
        situation_key: situation.key,
        verdict: args.verdict,
        mode: mode,
        root_entity: args.root_entity,
        cited_signal_ids: cited,
        note: Map.get(args, :note),
        recorded_by: recorded_by(actor)
      },
      authorize?: false
    )
  end

  # B-2752: sage has P3 authority. The SAME word means different things from
  # the two actors:
  #
  #   * the OWNER's `known` (Mission Control one-click) means "I know this,
  #     remove it from my queue" — dismissal, B-2620's designed UX;
  #   * SAGE's `known` (the agent key, platform_role :user) means "real, but
  #     already owned — coder run in flight / finding filed" — dismissing
  #     that would drop a true situation off the board, so the status is
  #     untouched and the in-flight ownership evidence carries it.
  #
  # `noise` / `duplicate` / `benign_change` dismiss from either actor;
  # `true_positive` → investigating from either.
  defp apply_verdict(situation, :known, :live, actor) when is_map(actor) do
    if Map.get(actor, :platform_role) == :admin do
      # The owner's "known" — remove it from the queue (B-2620 UX).
      Situation.record_verdict(situation, %{disposition: "known", status: :dismissed}, authorize?: false)
    else
      # The agent's "known" — real but already owned; keep it on the board.
      Situation.record_verdict(situation, %{disposition: "known"}, authorize?: false)
    end
  end

  defp apply_verdict(situation, verdict, :live, _actor) do
    status = if verdict == :true_positive, do: :investigating, else: :dismissed

    Situation.record_verdict(situation, %{disposition: to_string(verdict), status: status}, authorize?: false)
  end

  defp apply_verdict(situation, verdict, _shadow, _actor) do
    Situation.record_verdict(situation, %{shadow_disposition: to_string(verdict)}, authorize?: false)
  end

  defp recorded_by(nil), do: nil

  defp recorded_by(actor) do
    Enum.find_value([:email, :name, :key_name, :id], fn k ->
      case Map.get(actor, k) do
        nil -> nil
        v -> to_string(v)
      end
    end)
  end

  defp invalid(field, message), do: {:error, InvalidArgument.exception(field: field, message: message)}
end

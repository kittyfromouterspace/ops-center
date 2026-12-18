defmodule OpsCenter.Insight.SituationDisposition do
  @moduledoc """
  B-2482: one verdict recorded against a situation — the append-only history
  behind `Situation.disposition` (live) and `Situation.shadow_disposition`.

  Written only by `OpsCenter.Insight.Dispositions.record/2`, after the server
  re-checked every cited signal against the situation's evidence bundle and
  the root entity against its entities + neighbourhood. `situation_key` is kept
  alongside the id so the history stays readable after a re-key.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @verdicts [:true_positive, :noise, :duplicate, :known, :benign_change]
  @modes [:shadow, :live]

  def verdicts, do: @verdicts
  def modes, do: @modes

  postgres do
    table "situation_dispositions"
    repo OpsCenter.Repo

    references do
      reference :situation, on_delete: :delete
    end

    custom_indexes do
      index [:situation_id, :inserted_at]
    end
  end

  code_interface do
    define :create
    define :for_situation, args: [:situation_id]
    define :record_disposition, args: [:situation_id, :verdict, :root_entity, :cited_signal_ids]
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :situation_id,
        :situation_key,
        :verdict,
        :mode,
        :root_entity,
        :cited_signal_ids,
        :note,
        :recorded_by
      ]
    end

    read :for_situation do
      argument :situation_id, :uuid, allow_nil?: false
      filter expr(situation_id == ^arg(:situation_id))
      prepare build(sort: [inserted_at: :desc])
    end

    action :record_disposition, :map do
      description """
      Record a verdict on a situation. The server re-checks the evidence: every \
      cited id must be a signal in the situation's members or recent_changes, \
      and root_entity must be one of its entities or graph neighbours. mode \
      "shadow" (default) records the verdict without changing the situation's \
      status; "live" also sets its disposition and moves it (true_positive → \
      investigating, anything else → dismissed).
      """

      argument :situation_id, :uuid, allow_nil?: false
      argument :verdict, :atom, allow_nil?: false, constraints: [one_of: @verdicts]
      argument :root_entity, :string, allow_nil?: false
      argument :cited_signal_ids, {:array, :uuid}, allow_nil?: false
      argument :note, :string
      argument :mode, :atom, default: :shadow, constraints: [one_of: @modes]

      run fn input, context ->
        OpsCenter.Insight.Dispositions.record(input.arguments, context.actor)
      end
    end

    # B-2620: sage's shadow verdicts vs the owner's live ones. Read-only.
    action :disposition_agreement, :map do
      description "Agreement between shadow (sage) and live (owner) verdicts per situation, over the last `days` (default 14)."
      argument :days, :integer, default: 14, constraints: [min: 1, max: 90]

      run fn input, _context ->
        {:ok, OpsCenter.Insight.DispositionAgreement.report(input.arguments.days || 14)}
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # Agent keys are deliberately non-admin; a verdict is a report about a
    # shadow dashboard row, attributed to its actor, never an infra write.
    policy action_type([:read, :action]) do
      authorize_if actor_present()
    end

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :situation_key, :string, allow_nil?: false, public?: true

    attribute :verdict, :atom do
      allow_nil? false
      public? true
      constraints one_of: @verdicts
    end

    attribute :mode, :atom do
      allow_nil? false
      default :shadow
      public? true
      constraints one_of: @modes
    end

    attribute :root_entity, :string, allow_nil?: false, public?: true
    attribute :cited_signal_ids, {:array, :uuid}, allow_nil?: false, default: [], public?: true
    attribute :note, :string, public?: true
    attribute :recorded_by, :string, public?: true

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :situation, OpsCenter.Insight.Situation do
      allow_nil? false
      public? true
    end
  end
end

defmodule OpsCenter.Domain.RebootWave do
  @moduledoc """
  B-3042 (B-3041 slice 2): a fleet reboot wave as a DURABLE object.

  `Maintenance.RebootCampaign` inferred its state every tick from proposal rows
  (a `reboot-campaign/` trigger prefix and a 3-day lookback): there was no wave,
  no per-host phase, and no record of why it stopped. An agent could not start
  one, and a human could not see one. This row is that record.

    * **One active real wave, fleet-wide.** `active_slot` is `true` while a real
      wave is `:active` and `nil` otherwise, under a unique index, so two
      concurrent kick-offs cannot both create one: the loser re-reads and
      resumes the winner (B-3041 requirement 1/5).
    * **Deduped on the target.** `target_key` is the sorted `server@kernel` set
      the wave reboots. A completed wave for the same key is a no-op; a new
      kernel is a new key, so a new wave.
    * **Per-host state machine** in `hosts` (ordered as the fleet plan orders
      them): `pending → preflight → awaiting_approval → rebooting → verifying →
      done`, or `excluded` (a `:vm` host, B-3043) / `refused` (a dry-run
      verdict) / `aborted`.
    * **Durable abort.** `abort_reason` and the append-only `events` log say
      what stopped it and when, so a resume starts from evidence, not memory.

  Driven by `Maintenance.RebootWave` (engine) and `Maintenance.RebootWaveWorker`
  (the tick). The generic actions here are the MCP surface:
  `start_reboot_wave` and `reboot_wave_status`.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Maintenance.RebootWave

  postgres do
    table "reboot_waves"
    repo OpsCenter.Repo
  end

  code_interface do
    define :create_wave
    define :record, action: :update
    define :get, action: :read, get_by: [:id]
  end

  actions do
    defaults [:read]

    create :create_wave do
      accept [
        :target_key,
        :dry_run,
        :status,
        :active_slot,
        :hosts,
        :events,
        :started_by,
        :abort_reason,
        :completed_at,
        :approval_proposal_id
      ]
    end

    update :update do
      accept [
        :status,
        :active_slot,
        :hosts,
        :events,
        :abort_reason,
        :completed_at,
        :approval_proposal_id
      ]
    end

    action :start, :map do
      description """
      Start (or resume) a fleet reboot wave — ONE call; the wave computes its own \
      hosts, order and preconditions. `dry_run: true` (default) runs every \
      precondition for every host now and records the verdicts; it reboots nothing. \
      `dry_run: false` starts the real wave: one host at a time in fleet order \
      (Patroni leader last, compute hosts serialised), each verified before the \
      next, aborting the whole wave on the first failed assertion. Idempotent and \
      safe on every tick: an active wave is resumed, a finished wave for the same \
      kernel targets is a no-op. Returns `outcome` (started / resumed / \
      already_done / nothing_to_reboot / refused), `reason` for a refusal, and the \
      `wave` (id, status, per-host state).
      """

      argument :dry_run, :boolean do
        default true
        description "true (default) = verdicts only; false = the real wave."
      end

      run fn input, context ->
        RebootWave.start(
          dry_run: input.arguments.dry_run,
          started_by: started_by(context)
        )
      end
    end

    action :status, :map do
      description """
      The current (or most recent) reboot wave: id, status (active / completed / \
      aborted), dry_run, per-host state (pending / preflight / awaiting_approval / \
      rebooting / verifying / done / excluded / refused / aborted) with each \
      host's reason, the abort reason, and the event log. Read-only.
      """

      run fn _input, _context -> {:ok, RebootWave.status()} end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :target_key, :string do
      allow_nil? false
      public? true
    end

    attribute :dry_run, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:active, :completed, :aborted]
      allow_nil? false
      default :active
      public? true
    end

    attribute :active_slot, :boolean do
      public? true
    end

    attribute :hosts, {:array, :map} do
      default []
      public? true
    end

    attribute :events, {:array, :map} do
      default []
      public? true
    end

    attribute :abort_reason, :string do
      public? true
    end

    attribute :started_by, :string do
      public? true
    end

    # B-3046: the wave's single human gate (a `reboot_wave` proposal). No host is
    # walked until a person approves it; that approval covers every host.
    attribute :approval_proposal_id, :uuid do
      public? true
    end

    attribute :completed_at, :utc_datetime_usec do
      public? true
    end

    timestamps()
  end

  identities do
    # NULLs are distinct in a unique index, so any number of finished waves
    # coexist; only one row may hold `true`.
    identity :one_active_wave, [:active_slot]
  end

  @doc false
  def started_by(%{actor: %{email: email}}) when is_binary(email), do: to_string(email)
  def started_by(_), do: "system"
end

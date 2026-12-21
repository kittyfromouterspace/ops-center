defmodule OpsCenter.Domain.ReleaseChannel do
  @moduledoc """
  B-4874: how this installation follows the platform's signed release tags.

  One row (`name: "platform"`). Nothing is shipped to an installation: a
  release is a signed git tag, the installation's own builder checks the
  signature against `allowed_signers` and builds it, and the rollout goes
  through the normal repin path (`OpsCenter.ReleaseChannel.Rollout`).

  * `channel` — `:off` (default), `:stable` (vX.Y.Z), `:candidate` (also
    vX.Y.Z-rc.N). Cannot leave `:off` without signers.
  * `mode` — `:notify` (build and verify, then tell), `:approve` (default:
    a proposal on the Approvals screen starts the rollout), `:auto` (roll out
    inside the window). A release whose tag says `Migrations: breaking` always
    needs approval.
  * window — UTC hours `[window_start_hour, window_end_hour)` on
    `window_days` (ISO 1 = Monday … 7 = Sunday; empty = every day). Only
    `:auto` uses it.
  * `paused_at` / `paused_reason` — set when a channel rollout fails or
    regresses; nothing new starts until an operator resumes.
  * `allowed_signers` — public keys only, set by `:set_signers`, which the
    install playbook calls through `OpsCenter.Release.Bootstrap`; the web UI
    shows fingerprints and cannot change them.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Access.Checks.FleetOperator
  alias OpsCenter.ReleaseChannel.Signers
  alias OpsCenter.ReleaseChannel.Status

  postgres do
    table "release_channels"
    repo OpsCenter.Repo
  end

  code_interface do
    define :ensure
    define :configure
    define :set_signers
    define :pause, args: [:reason]
    define :resume
    define :record_check
  end

  actions do
    defaults [:read]

    action :status, :string do
      description "The release channel, its signers' fingerprints and recent releases, as JSON."
      run fn _input, _context -> {:ok, Status.render()} end
    end

    action :set_channel, :string do
      description "Change the channel, mode or window. Omitted arguments stay as they are."

      argument :channel, :atom do
        constraints one_of: [:off, :stable, :candidate]
      end

      argument :mode, :atom do
        constraints one_of: [:notify, :approve, :auto]
      end

      argument :window_days, {:array, :integer}
      argument :window_start_hour, :integer
      argument :window_end_hour, :integer

      run fn input, context ->
        attrs = Map.reject(input.arguments, fn {_, v} -> is_nil(v) end)

        case __MODULE__.configure(__MODULE__.get(), attrs, actor: context.actor) do
          {:ok, ch} ->
            {:ok,
             "release channel #{ch.channel}, mode #{ch.mode}, window days #{inspect(ch.window_days)} " <>
               "#{ch.window_start_hour}:00-#{ch.window_end_hour}:00 UTC"}

          {:error, e} ->
            {:error, Exception.message(e)}
        end
      end
    end

    action :resume_channel, :string do
      description "Resume a paused release channel."

      run fn _input, context ->
        channel = __MODULE__.get()

        case __MODULE__.resume(channel, actor: context.actor) do
          {:ok, _} ->
            retried =
              case OpsCenter.ReleaseChannel.Rollout.reopen_failed() do
                %{version: v} -> "; retrying #{v}"
                _ -> ""
              end

            {:ok, "release channel resumed (was paused: #{channel.paused_reason || "not paused"})#{retried}"}

          {:error, e} ->
            {:error, Exception.message(e)}
        end
      end
    end

    # B-5134: no waiting for the next automatic check after a release is tagged.
    action :check_now, :string do
      description "Look for a new signed platform release now."

      run fn _input, _context ->
        check = OpsCenter.ReleaseChannel.Poller.check_now()

        {:ok,
         Jason.encode!(%{check: check, status: Status.data()},
           pretty: true
         )}
      end
    end

    create :ensure do
      description "Create the platform channel row if it does not exist (off, approve)."
      upsert? true
      upsert_identity :unique_name
      upsert_fields []
      change set_attribute(:name, "platform")
    end

    update :configure do
      require_atomic? false
      accept [:channel, :mode, :window_days, :window_start_hour, :window_end_hour]
      validate &__MODULE__.validate_configuration/2
    end

    update :set_signers do
      require_atomic? false
      accept [:allowed_signers]
      validate &__MODULE__.validate_signers/2
    end

    update :pause do
      require_atomic? false
      argument :reason, :string, allow_nil?: false
      change set_attribute(:paused_reason, arg(:reason))
      change set_attribute(:paused_at, &DateTime.utc_now/0)
    end

    update :resume do
      require_atomic? false
      change set_attribute(:paused_reason, nil)
      change set_attribute(:paused_at, nil)
    end

    update :record_check do
      require_atomic? false
      accept [:last_error]
      change set_attribute(:last_checked_at, &DateTime.utc_now/0)
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if FleetOperator
    end

    policy action(:status) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if FleetOperator
    end

    policy action([:set_channel, :resume_channel, :check_now]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      default "platform"
    end

    attribute :channel, :atom do
      allow_nil? false
      public? true
      default :off
      constraints one_of: [:off, :stable, :candidate]
    end

    attribute :mode, :atom do
      allow_nil? false
      public? true
      default :approve
      constraints one_of: [:notify, :approve, :auto]
    end

    attribute :window_days, {:array, :integer} do
      allow_nil? false
      public? true
      default []
    end

    attribute :window_start_hour, :integer do
      allow_nil? false
      public? true
      default 0
      constraints min: 0, max: 23
    end

    attribute :window_end_hour, :integer do
      allow_nil? false
      public? true
      default 24
      constraints min: 1, max: 24
    end

    attribute :allowed_signers, :string do
      public? true
      description "OpenSSH allowed-signers text: public keys only."
    end

    attribute :paused_at, :utc_datetime_usec, public?: true
    attribute :paused_reason, :string, public?: true
    attribute :last_checked_at, :utc_datetime_usec, public?: true
    attribute :last_error, :string, public?: true

    timestamps()
  end

  identities do
    identity :unique_name, [:name]
  end

  @doc false
  def validate_configuration(changeset, _context) do
    channel = Ash.Changeset.get_attribute(changeset, :channel)
    signers = Ash.Changeset.get_attribute(changeset, :allowed_signers)
    days = Ash.Changeset.get_attribute(changeset, :window_days) || []
    from = Ash.Changeset.get_attribute(changeset, :window_start_hour)
    to = Ash.Changeset.get_attribute(changeset, :window_end_hour)

    cond do
      channel != :off and match?({:error, _}, Signers.parse(signers)) ->
        {:error, field: :channel, message: "set the release signers before switching the channel on"}

      not Enum.all?(days, &(&1 in 1..7)) ->
        {:error, field: :window_days, message: "days are 1 (Monday) to 7 (Sunday)"}

      is_integer(from) and is_integer(to) and from >= to ->
        {:error, field: :window_end_hour, message: "must be after window_start_hour"}

      true ->
        :ok
    end
  end

  @doc false
  def validate_signers(changeset, _context) do
    case Signers.parse(Ash.Changeset.get_attribute(changeset, :allowed_signers)) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, field: :allowed_signers, message: inspect(reason)}
    end
  end

  @doc "The platform channel, created (off) on first use. System read."
  @spec get() :: struct()
  def get do
    ensure!(%{}, authorize?: false)
  end

  @doc "Is `at` inside the channel's rollout window? (pure)"
  @spec in_window?(map(), DateTime.t()) :: boolean()
  def in_window?(channel, %DateTime{} = at) do
    day_ok = channel.window_days in [nil, []] or Date.day_of_week(at) in channel.window_days
    day_ok and at.hour >= channel.window_start_hour and at.hour < channel.window_end_hour
  end
end

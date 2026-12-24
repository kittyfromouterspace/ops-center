defmodule OpsCenter.ControlPlane.CapabilityGrants do
  @moduledoc """
  Issue / verify / revoke subject-bound capability grants (B-1452).

  This is the issuing and verifying half of the internal-API credential
  model that replaces the shared `INTERNAL_API_TOKEN` bearer. The
  plaintext token exists in exactly two places: the return value of
  `issue/2` (so it can be delivered to the subject once) and the
  subject itself. Only the SHA-256 hash is persisted.

  Verification (`verify/1`) is a pure status/expiry/hash check — it
  performs NO authorization. Scope enforcement (does this grant's
  subject match what the request claims?) is the caller's job, in the
  plug/controller layer, per the ticket's "bind the plug to the grant
  subject before controller code runs".

  Deliberately out of scope here (operator-gated, per the B-1452
  slice plan): revoking `INTERNAL_API_TOKEN`, single-write cutover,
  and any fleet credential rotation.
  """

  alias Ecto.Adapters.SQL
  alias OpsCenter.Domain.CapabilityGrant
  alias OpsCenter.Repo
  alias OpsCenter.Vault

  require Ash.Query
  require Logger

  @token_bytes 32

  @doc "SHA-256 hex digest of a bearer token (the lookup key). Same convention as VmBootToken."
  def hash_token(token) when is_binary(token) do
    :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
  end

  @doc """
  Issue a grant for `grant_type`. Returns `{:ok, grant, plaintext}` —
  the plaintext is delivered exactly once and is not recoverable.

  Accepts the scope fields (`:subject` plus per-type `:slug`,
  `:server_name`, `:placement_name`), `:capabilities`,
  `:expires_at` (nil = no expiry) and `:rotation_generation`.
  The plaintext is also Cloak-sealed onto the row (`token_sealed`) so
  env re-renders can be idempotent (see `issue_or_existing/2`) — it is
  never returned by any read action.
  """
  def issue(grant_type, attrs) do
    token = generate_token()
    now = DateTime.utc_now()

    create_attrs =
      attrs
      |> Map.new()
      |> Map.put_new(:issued_at, now)
      |> Map.merge(%{
        grant_type: grant_type,
        token_hash: hash_token(token),
        token_sealed: seal(token)
      })

    case CapabilityGrant.create(create_attrs, authorize?: false) do
      {:ok, grant} ->
        {:ok, grant, token}

      {:error, error} ->
        Logger.warning(
          "CapabilityGrants.issue rejected grant_type=#{inspect(grant_type)}: #{error |> Exception.message() |> String.split("\n") |> List.first()}"
        )

        {:error, error}
    end
  end

  @doc """
  Idempotent issuance for a subject seat (slice 3): returns the seated
  grant's plaintext, rotating the seat in place only when the seated
  grant has EXPIRED or its sealed plaintext is unreadable. EnvBuilder
  calls this on every render — a regen must produce the SAME
  credential, or every config regen would rotate the subject's token
  and restart the VM.

  Concurrent issuers for ONE seat are serialised (B-3256): each takes a
  blocking, transaction-scoped advisory lock on the seat before reading it,
  so the second waits for the first to commit and then serves the first's
  grant. Without it both read "no grant", both INSERT, and the loser's
  insert waited behind the winner's open transaction and failed on
  `capability_grants_active_seat_index` (2026-11-29: three times during
  example_app's grant roll-out). That raise is not an `{:error, _}`: an Ash
  action failing inside an outer transaction rolls the outer transaction
  back by throwing, so the "re-read the winner" branch below never ran and
  the whole actuation died.

  The lock is held until the OUTERMOST transaction ends: inside the
  reconciler's actuation transaction that is the end of the actuation (a
  second issuer for the same seat is, by then, a second actuation of the
  same placement, which is what should wait).
  """
  def issue_or_existing(grant_type, attrs) do
    subject = %{
      grant_type: grant_type,
      slug: scope_value(attrs, :slug),
      server_name: scope_value(attrs, :server_name),
      placement_name: scope_value(attrs, :placement_name)
    }

    # Never Repo.rollback in here: nested in the actuation transaction it
    # would abort the actuation. The result rides out as the fn's value.
    case Repo.transaction(fn -> locked_issue_or_existing(grant_type, attrs, subject) end) do
      {:ok, result} -> result
      {:error, _} -> {:error, :issue_failed}
    end
  end

  @doc "The advisory-lock key for one grant seat. Public so tests can contend on it."
  def seat_lock_key(subject) do
    "capability_grant_seat:" <>
      Enum.map_join(
        [:grant_type, :slug, :server_name, :placement_name],
        "|",
        &to_string(Map.get(subject, &1) || "")
      )
  end

  defp locked_issue_or_existing(grant_type, attrs, subject) do
    SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1::text))", [seat_lock_key(subject)])

    case find_active(subject) do
      {:ok, %CapabilityGrant{} = grant} ->
        if expired?(grant) do
          rotate_in_place(grant, attrs)
        else
          case plaintext_for_grant(grant) do
            {:ok, plaintext} ->
              {:ok, grant, plaintext}

            _ ->
              Logger.warning("CapabilityGrants: sealed plaintext unreadable for subject=#{grant.subject} — rotating seat")

              rotate_in_place(grant, attrs)
          end
        end

      _ ->
        case issue(grant_type, attrs) do
          {:ok, grant, token} ->
            {:ok, grant, token}

          # Unique-seat race: the other issuer won; serve its grant.
          {:error, _} ->
            case find_active(subject) do
              {:ok, %CapabilityGrant{} = grant} ->
                with {:ok, plaintext} <- plaintext_for_grant(grant) do
                  {:ok, grant, plaintext}
                end

              _ ->
                {:error, :issue_failed}
            end
        end
    end
  end

  defp rotate_in_place(grant, attrs) do
    token = generate_token()
    now = DateTime.utc_now()

    # A rotation must never inherit a STALE expiry: take the caller's
    # expires_at only if it is in the future, else drop it (no expiry).
    expires_at = scope_value(attrs, :expires_at)

    expires_at =
      if is_struct(expires_at, DateTime) and DateTime.after?(expires_at, now) do
        expires_at
      end

    update_attrs = %{
      token_hash: hash_token(token),
      token_sealed: seal(token),
      issued_at: now,
      expires_at: expires_at
    }

    case CapabilityGrant.reissue_token(grant, update_attrs, authorize?: false) do
      {:ok, fresh} -> {:ok, fresh, token}
      {:error, error} -> {:error, error}
    end
  end

  defp find_active(subject) do
    require Ash.Query

    query =
      CapabilityGrant
      |> Ash.Query.filter(grant_type == ^subject.grant_type and status == :active)
      |> seat_scope_filter(:slug, subject.slug)
      |> seat_scope_filter(:server_name, subject.server_name)
      |> seat_scope_filter(:placement_name, subject.placement_name)

    case Ash.read(query, authorize?: false) do
      {:ok, [%CapabilityGrant{} = grant | _]} -> {:ok, grant}
      {:ok, []} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp seat_scope_filter(query, field, nil), do: Ash.Query.filter(query, is_nil(^Ash.Expr.ref(field)))

  defp seat_scope_filter(query, field, value) do
    Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^value)
  end

  defp seal(plaintext) when is_binary(plaintext) do
    Vault.encrypt!(plaintext)
  end

  defp scope_value(attrs, key) do
    map = Map.new(attrs)

    case Map.get(map, key) do
      nil -> nil
      "" -> nil
      value when is_binary(value) -> String.trim(value)
      value -> value
    end
  end

  @doc """
  Decrypt the sealed plaintext of a grant. The ONLY path from storage
  back to plaintext — used at EnvBuilder render time so a re-render is
  idempotent. Never exposed through any read action.
  """
  def plaintext_for_grant(%CapabilityGrant{token_sealed: sealed}) when is_binary(sealed) do
    Vault.decrypt(sealed)
  end

  def plaintext_for_grant(_), do: {:error, :no_sealed_token}

  @doc """
  EnvBuilder render-time helper (slice 3): the plaintext for the
  runtime-heartbeat grant of `(project, server, placement)`, issued
  idempotently. Returns nil on ANY failure — the caller falls back to
  the legacy shared bearer, so a grant-store hiccup degrades to
  today's behaviour rather than breaking env rendering.

  Only called when the project's `CAPABILITY_GRANTS=enabled` flag is
  on (the flag check lives in EnvBuilder, next to the other config
  gates).
  """
  def heartbeat_env_token(project, server_name, placement_name) do
    placement = if is_binary(placement_name), do: String.trim(placement_name)
    # "default" and "" and nil are the SAME seat — the grant stores nil.
    placement = if placement in ["", "default"], do: nil, else: placement

    subject =
      if placement in [nil, ""] do
        "#{project.slug}@#{server_name}"
      else
        "#{project.slug}@#{server_name}/placement:#{placement}"
      end

    case issue_or_existing(:runtime_heartbeat,
           subject: subject,
           slug: project.slug,
           server_name: server_name,
           placement_name: placement,
           capabilities: [:heartbeat_write]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning(
          "CapabilityGrants.heartbeat_env_token failed for subject=#{subject}: #{inspect(error)} — falling back to the shared bearer"
        )

        nil
    end
  end

  @doc """
  EnvBuilder render-time helper (B-1971): the plaintext of `project`'s
  `:project_domains` grant — the only credential the custom-domain API
  (`ProjectDomainsController`) accepts for that project. Issued idempotently,
  one seat per project. Returns nil on ANY failure; there is no shared-bearer
  fallback for this endpoint, so the project simply cannot manage domains until
  a re-render succeeds.
  """
  def domains_env_token(project) do
    subject = "#{project.slug}/domains"

    case issue_or_existing(:project_domains,
           subject: subject,
           slug: project.slug,
           capabilities: [:domains_write]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning("CapabilityGrants.domains_env_token failed for subject=#{subject}: #{inspect(error)}")

        nil
    end
  end

  @doc """
  EnvBuilder render-time helper (B-2321): the plaintext of `project`'s
  `:gate_runner` grant, which `StepTimingsController` accepts for posting and
  reading harness-gate step timings. Issued idempotently, one seat per
  project. Returns nil on any failure; the runner then falls back to its
  configured gate deadline.
  """
  def step_timings_env_token(project) do
    subject = "#{project.slug}/gate_runner"

    case issue_or_existing(:gate_runner,
           subject: subject,
           slug: project.slug,
           capabilities: [:record_step_timings, :read_step_timings]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning("CapabilityGrants.step_timings_env_token failed for subject=#{subject}: #{inspect(error)}")

        nil
    end
  end

  @doc """
  EnvBuilder render-time helper (B-1452): the plaintext of the build worker's
  `:build_worker` grant, which the build-queue and artifact-registration
  endpoints accept (`OpsCenterWeb.Plugs.RequireBuildWorker`). Issued
  idempotently, one seat per project. Returns nil on any failure; the worker
  then falls back to the shared bearer while `BUILD_API_SHARED_BEARER=allow`.
  """
  def build_worker_env_token(project) do
    subject = "#{project.slug}/build_worker"

    case issue_or_existing(:build_worker,
           subject: subject,
           slug: project.slug,
           capabilities: [:build_write]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning("CapabilityGrants.build_worker_env_token failed for subject=#{subject}: #{inspect(error)}")

        nil
    end
  end

  @doc """
  EnvBuilder render-time helper (B-54): the plaintext of `project`'s
  `:github_token_minter` grant, the only credential
  `POST /api/internal/github-token` accepts. Issued idempotently, one seat per
  project. Returns nil on any failure; the project then cannot mint until a
  re-render succeeds (fail closed).
  """
  def github_token_env_token(project) do
    subject = "#{project.slug}/github_token"

    case issue_or_existing(:github_token_minter,
           subject: subject,
           slug: project.slug,
           capabilities: [:mint_github_token]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning("CapabilityGrants.github_token_env_token failed for subject=#{subject}: #{inspect(error)}")

        nil
    end
  end

  @doc """
  EnvBuilder render-time helper (B-19): the plaintext of `project`'s
  `:dev_secrets_reader` grant, the only credential
  `POST /api/internal/dev-secrets/:slug` accepts. Issued idempotently, one
  seat per project; nil on any failure (fail closed).
  """
  def dev_secrets_env_token(project) do
    subject = "#{project.slug}/dev_secrets"

    case issue_or_existing(:dev_secrets_reader,
           subject: subject,
           slug: project.slug,
           capabilities: [:read_dev_secrets]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning("CapabilityGrants.dev_secrets_env_token failed for subject=#{subject}: #{inspect(error)}")

        nil
    end
  end

  @doc """
  EnvBuilder render-time helper (B-1452): the plaintext of `project`'s
  `:ssh_cert_minter` grant, the ONLY credential `POST /api/internal/ssh-cert`
  accepts. A minted cert is NOPASSWD-sudo `ops-agent` on every host, so the
  shared bearer every tenant VM holds must never reach it. Issued idempotently,
  one seat per project. Returns nil on any failure; the project then cannot
  mint until a re-render succeeds (fail closed, no shared-bearer fallback).
  """
  def ssh_cert_env_token(project) do
    subject = "#{project.slug}/ssh_cert"

    case issue_or_existing(:ssh_cert_minter,
           subject: subject,
           slug: project.slug,
           capabilities: [:mint_ssh_cert]
         ) do
      {:ok, _grant, plaintext} ->
        plaintext

      {:error, error} ->
        Logger.warning("CapabilityGrants.ssh_cert_env_token failed for subject=#{subject}: #{inspect(error)}")

        nil
    end
  end

  @doc """
  B-39: seat `server_name`'s `:host_observation` grant from the SHA-256 hex
  of its token. OpsCenter never sees the plaintext: the deployment's secret
  store holds it and the host role delivers it. The same hash again is a
  no-op. A different hash re-keys the seat in place, so the old token stops
  verifying at once. The server must be registered.

  Returns `{:ok, grant}` or `{:error, :invalid_hash | :unknown_server | term}`.
  """
  def register_host_observation(server_name, sha256_hex) when is_binary(server_name) do
    hash = if is_binary(sha256_hex), do: String.trim(sha256_hex)

    with true <-
           (is_binary(hash) and Regex.match?(~r/\A[0-9a-f]{64}\z/, hash)) ||
             {:error, :invalid_hash},
         {:ok, _server} <- known_server(server_name) do
      subject = %{
        grant_type: :host_observation,
        slug: nil,
        server_name: server_name,
        placement_name: nil
      }

      case Repo.transaction(fn ->
             SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1::text))", [
               seat_lock_key(subject)
             ])

             seat_host_grant(subject, hash)
           end) do
        {:ok, result} -> result
        {:error, error} -> {:error, error}
      end
    end
  end

  defp known_server(name) do
    case OpsCenter.Domain.Server.by_name(name, authorize?: false) do
      {:ok, %{} = server} -> {:ok, server}
      _ -> {:error, :unknown_server}
    end
  end

  defp seat_host_grant(subject, hash) do
    case find_active(subject) do
      {:ok, %CapabilityGrant{token_hash: ^hash} = grant} ->
        {:ok, grant}

      {:ok, %CapabilityGrant{} = grant} ->
        CapabilityGrant.reissue_token(
          grant,
          %{token_hash: hash, token_sealed: nil, issued_at: DateTime.utc_now(), expires_at: nil},
          authorize?: false
        )

      _ ->
        CapabilityGrant.create(
          %{
            grant_type: :host_observation,
            subject: "host:#{subject.server_name}",
            server_name: subject.server_name,
            capabilities: [:host_report, :heartbeat_write],
            token_hash: hash,
            issued_at: DateTime.utc_now()
          },
          authorize?: false
        )
    end
  end

  @doc """
  Verify a presented bearer token. Returns `{:ok, grant}` or
  `{:error, :not_found | :revoked | :expired}`. Never logs or returns
  the presented material.
  """
  def verify(token) when is_binary(token) do
    case CapabilityGrant.get_by_token_hash(hash_token(token),
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %CapabilityGrant{status: :revoked} = _grant} ->
        {:error, :revoked}

      {:ok, %CapabilityGrant{} = grant} ->
        if expired?(grant) do
          {:error, :expired}
        else
          {:ok, grant}
        end

      _ ->
        {:error, :not_found}
    end
  end

  def verify(_), do: {:error, :not_found}

  @doc "Revoke a grant. Idempotent: revoking twice keeps the first revocation stamp."
  def revoke(%CapabilityGrant{} = grant) do
    case CapabilityGrant.revoke(grant, authorize?: false) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc "Stamp the audit fields on successful use."
  def touch_used(%CapabilityGrant{} = grant, calling_ip) do
    case CapabilityGrant.touch_used(grant, %{calling_ip: calling_ip}, authorize?: false) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
  end

  defp expired?(%CapabilityGrant{expires_at: nil}), do: false

  defp expired?(%CapabilityGrant{expires_at: expires_at}) do
    DateTime.after?(DateTime.utc_now(), expires_at)
  end

  defp generate_token do
    @token_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end
end

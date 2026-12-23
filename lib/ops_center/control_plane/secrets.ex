defmodule OpsCenter.ControlPlane.Secrets do
  @moduledoc """
  Boot-time secret bundle for VMs.

  The actuator calls `issue_boot_token/4` just before instructing
  Fusebox to start a VM. We resolve the project's full env map (core
  config + cluster identity + all `ContainerBindings`-resolved
  secrets) right then, encrypt the snapshot via Cloak, and store it
  on a `VmBootToken` row. The plaintext token is returned to the
  caller; Fusebox writes it to `/run/ops/boot-token` inside the VM's
  rootfs.

  At boot, the VM presents the token to
  `POST /api/internal/secrets/bundle`, which calls
  `consume_token/2` here. The bundle is the frozen snapshot — Secret
  edits between issue and fetch do *not* leak into the in-flight boot.

  See `docs/manifest.md` §5.1 for the broader migration off env
  files.
  """

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.VmBootToken
  alias OpsCenter.Vault

  require Logger

  # First-fetch validity window for a per-VM boot token. 60s was too tight:
  # a cold/first boot (e.g. a freshly-resized rootfs) can take longer than
  # that to reach the ops_center_runtime bootstrap, so the token expired before
  # first use and the VM crash-looped forever (the boot-token self-heal trap;
  # app.example.com 503 on 2026-06-03). Once consumed, re-fetch ignores TTL, so
  # this only widens the FIRST-fetch window. The security cost of a 5-minute
  # window is far smaller than permanent crash-loops on every deploy.
  @default_ttl_seconds 300

  @doc """
  Snapshot the full env map for `(project, server_name, hash, vm_name)`,
  encrypt it with Cloak, persist a token row, and return the plaintext
  token plus the resolved bundle (so the caller can pass them on
  without round-tripping through the DB).

  `opts`:
    * `:config_hash` — sha256 to embed in the snapshot as `CONFIG_HASH`.
    * `:ttl_seconds` — how long the token stays valid for the *first*
      fetch. Once consumed, idempotent re-fetch ignores TTL. Default
      `#{@default_ttl_seconds}`.
  """
  @spec issue_boot_token(map(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{token: String.t(), bundle: map(), token_row: struct()}}
          | {:error, term()}
  def issue_boot_token(project, server_name, artifact_hash, vm_name, opts \\ [])
      when is_binary(server_name) and is_binary(artifact_hash) and is_binary(vm_name) do
    config_hash = Keyword.get(opts, :config_hash)
    ttl = Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)

    bundle =
      EnvBuilder.bundle_secrets_map(project, server_name,
        artifact_hash: artifact_hash,
        config_hash: config_hash
      )

    case seal(bundle) do
      {:ok, sealed} ->
        token = generate_token()
        token_hash = hash_token(token)
        now = DateTime.utc_now()
        expires = DateTime.shift(now, second: ttl)

        attrs = %{
          project_id: project.id,
          slug: project.slug,
          artifact_hash: artifact_hash,
          server_name: server_name,
          vm_name: vm_name,
          token_hash: token_hash,
          sealed_bundle: sealed,
          issued_at: now,
          expires_at: expires
        }

        # B-16: committed on its own, never inside the caller's transaction.
        # The reconciler's dispatch holds one transaction across the whole
        # actuation, Fusebox RPC included; a row inserted inside it is
        # invisible to the VM's bundle fetch until that RPC returns.
        case outside_transaction(fn -> VmBootToken.create(attrs, authorize?: false) end) do
          {:ok, row} ->
            Logger.info(
              "Secrets.issue_boot_token slug=#{project.slug} server=#{server_name} vm=#{vm_name} hash=#{short(artifact_hash)} keys=#{map_size(bundle)} expires_in=#{ttl}s"
            )

            {:ok, %{token: token, bundle: bundle, token_row: row}}

          {:error, reason} = err ->
            Logger.error("Secrets.issue_boot_token failed slug=#{project.slug} reason=#{inspect(reason)}")

            err
        end

      {:error, reason} = err ->
        Logger.error("Secrets.issue_boot_token seal failed slug=#{project.slug} reason=#{inspect(reason)}")

        err
    end
  end

  @doc """
  B-16: run `fun` so that what it writes commits on its own.

  Inside a transaction (and `enabled`), `fun` runs in a separate process:
  that process checks out its own pool connection, so its writes commit
  immediately and stay committed whatever the caller's transaction does.
  Outside a transaction it runs inline.

  `enabled` defaults to `boot_token_own_transaction?/1`, `false` in the test
  config: under the SQL sandbox every process shares the test's connection,
  so a second process would wait for the caller's transaction and deadlock.
  """
  @spec outside_transaction((-> result), boolean(), timeout()) ::
          result | {:error, :timeout | {:boot_token_insert, term()}}
        when result: term()
  def outside_transaction(fun, enabled \\ boot_token_own_transaction?(), timeout \\ 30_000) when is_function(fun, 0) do
    if enabled and OpsCenter.Repo.in_transaction?() do
      # Keep the caller's pool (the reconciler routes through
      # ControlPlaneRepo via put_dynamic_repo, which a new process does not
      # inherit).
      repo = OpsCenter.Repo.get_dynamic_repo()

      # Not linked: the caller is the reconciler Loop, which does not trap
      # exits. A crash in a linked task (pool checkout timeout, Ash raise)
      # would kill it with an uncatchable exit signal. A slow insert is
      # stopped, so it cannot land after we reported failure.
      task =
        Task.Supervisor.async_nolink(OpsCenter.TaskSupervisor, fn ->
          OpsCenter.Repo.put_dynamic_repo(repo)
          fun.()
        end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, {:boot_token_insert, reason}}
        nil -> {:error, :timeout}
      end
    else
      fun.()
    end
  end

  @doc "Whether boot tokens commit in their own transaction (default `true`)."
  @spec boot_token_own_transaction?(term()) :: boolean()
  def boot_token_own_transaction?(value \\ Application.get_env(:ops_center, :boot_token_own_transaction)),
    do: value != false

  @doc """
  Validate a presented token and return its bundle.

    * unknown token → `{:error, :not_found}`
    * `status: :disabled` + unconsumed → `{:error, :disabled}`. A
      never-consumed token that was disabled (heartbeat auto-disable,
      operator override) cannot be used to fetch a bundle.
    * `status: :disabled` + previously consumed → idempotent return
      of the sealed bundle. The token was already consumed once (proving
      the VM legitimately received its secrets), so a heart-restarted
      BEAM may re-fetch the same frozen snapshot. The security goal of
      disable — preventing replay of a leaked boot-token file by a
      different VM — is preserved because unconsumed tokens are still
      rejected.
    * unconsumed + expired → `{:error, :expired}`
    * unconsumed + fresh → consume (record `calling_ip`, set
      `consumed_at`) and return `{:ok, bundle}`
    * consumed + active → idempotent return of the same sealed
      bundle. Re-reads work freely while active so a no-rebuild VM
      restart (or a hot-deploy refresh) can pick up the same secrets.

  `calling_ip` is recorded for audit on first consume only.
  """
  @spec consume_token(String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :disabled | :expired | term()}
  def consume_token(token, calling_ip \\ nil) when is_binary(token) do
    token_hash = hash_token(token)

    case VmBootToken.get_by_token_hash(token_hash, authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, %{status: :disabled, consumed_at: %DateTime{}} = row} ->
        Logger.info(
          "Secrets.consume_token idempotent-despite-disabled slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} ip=#{calling_ip}"
        )

        do_consume(row, calling_ip)

      {:ok, %{status: :disabled} = row} ->
        Logger.info(
          "Secrets.consume_token disabled slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} ip=#{calling_ip}"
        )

        {:error, :disabled}

      {:ok, %{consumed_at: nil, expires_at: %DateTime{} = expires_at} = row} ->
        if DateTime.after?(DateTime.utc_now(), expires_at) do
          Logger.info(
            "Secrets.consume_token expired slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} ip=#{calling_ip}"
          )

          {:error, :expired}
        else
          do_consume(row, calling_ip)
        end

      {:ok, row} ->
        do_consume(row, calling_ip)

      {:error, _} = err ->
        err
    end
  end

  defp do_consume(%{consumed_at: nil} = row, calling_ip) do
    with {:ok, bundle} <- unseal(row.sealed_bundle),
         {:ok, _updated} <-
           VmBootToken.mark_consumed(row, %{calling_ip: calling_ip}, authorize?: false) do
      Logger.info(
        "Secrets.consume_token first-fetch slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} ip=#{calling_ip}"
      )

      {:ok, bundle}
    end
  end

  defp do_consume(%{} = row, _calling_ip) do
    case unseal(row.sealed_bundle) do
      {:ok, bundle} ->
        Logger.debug("Secrets.consume_token idempotent slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name}")

        {:ok, bundle}

      {:error, _} = err ->
        err
    end
  end

  ## Lifecycle

  @doc """
  Disable a token. Subsequent fetches return `{:error, :disabled}`.
  Idempotent: disabling an already-disabled token is `:ok`.
  """
  @spec disable_token(struct() | String.t()) :: :ok | {:error, term()}
  def disable_token(token) when is_binary(token) do
    token_hash = hash_token(token)

    case VmBootToken.get_by_token_hash(token_hash, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> disable_token(row)
      {:error, _} = err -> err
    end
  end

  def disable_token(%{status: :disabled}), do: :ok

  def disable_token(%{} = row) do
    case VmBootToken.disable(row, authorize?: false) do
      {:ok, _} ->
        Logger.info("Secrets.disable_token slug=#{row.slug} vm=#{row.vm_name}")
        :ok

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Re-enable a previously-disabled token. Idempotent on already-active
  tokens. Used by the hot-deploy path to allow a fresh `refresh!/0`
  call from inside the VM.
  """
  @spec enable_token(struct() | String.t()) :: :ok | {:error, term()}
  def enable_token(token) when is_binary(token) do
    token_hash = hash_token(token)

    case VmBootToken.get_by_token_hash(token_hash, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, row} -> enable_token(row)
      {:error, _} = err -> err
    end
  end

  def enable_token(%{status: :active}), do: :ok

  def enable_token(%{} = row) do
    case VmBootToken.enable(row, authorize?: false) do
      {:ok, _} ->
        Logger.info("Secrets.enable_token slug=#{row.slug} vm=#{row.vm_name}")
        :ok

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Disable every active token issued for `(slug, artifact_hash)`.
  Called from the heartbeat-driven auto-disable once all replicas
  for that pair report converged + healthy. Idempotent.

  Only disables tokens that have been consumed at least once —
  unconsumed tokens are still needed for VM boot and must not be
  revoked based on stale heartbeat data from a previous instance.
  """
  @spec disable_for_replica(String.t(), String.t()) :: :ok
  def disable_for_replica(slug, artifact_hash) when is_binary(slug) and is_binary(artifact_hash) do
    case VmBootToken.active_for_replica(slug, artifact_hash, authorize?: false) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        rows
        |> Enum.filter(&(&1.consumed_at != nil))
        |> Enum.each(&disable_token/1)

        :ok

      {:error, reason} ->
        Logger.warning(
          "Secrets.disable_for_replica failed slug=#{slug} hash=#{short(artifact_hash)} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  @doc """
  B-069: rotate an unconsumed boot token in place.

  Mints a fresh random token + fresh TTL on the existing row and leaves
  `consumed_at` nil. Returns the new plaintext token so the caller can
  re-push it into the still-running VM (heart restarts re-exec the daemon
  in-VM and never call back through Fusebox, so a live token must be
  re-staged out-of-band; see `OpsCenter.Jobs.BootTokenRefresher`).

  B-091: also re-seals `sealed_bundle` from the project's *current*
  bindings, so a Secret/`:bundle`-binding change made after the token was
  minted reaches the VM on its next bootstrap instead of re-delivering the
  original (now stale) snapshot forever. Re-seal is best-effort: if it
  fails we still rotate the token with the existing bundle — B-069's
  liveness guarantee (a live token must never lapse while the VM is still
  trying to bootstrap) outranks freshness.

  Caller must only invoke this on active, never-consumed rows
  (`VmBootToken.refresh_candidates`). The short TTL is preserved, so a
  leaked *old* token still expires on its original schedule.
  """
  @spec refresh_boot_token(struct(), keyword()) ::
          {:ok, %{token: String.t(), token_row: struct()}} | {:error, term()}
  def refresh_boot_token(%VmBootToken{} = row, opts \\ []) do
    ttl = Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)
    token = generate_token()
    now = DateTime.utc_now()

    attrs =
      maybe_reseal(
        %{
          token_hash: hash_token(token),
          issued_at: now,
          expires_at: DateTime.shift(now, second: ttl)
        },
        row
      )

    case VmBootToken.refresh(row, attrs, authorize?: false) do
      {:ok, updated} ->
        Logger.info(
          "Secrets.refresh_boot_token slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} hash=#{short(row.artifact_hash)} expires_in=#{ttl}s"
        )

        {:ok, %{token: token, token_row: updated}}

      {:error, reason} = err ->
        Logger.warning(
          "Secrets.refresh_boot_token failed slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} reason=#{inspect(reason)}"
        )

        err
    end
  end

  @doc """
  B-091: re-seal the boot-token bundle a *running* VM re-fetches on restart
  so a `:bundle` ContainerBinding/Secret change reaches it without a full
  version swap.

  Driven from the reconciler's `apply_config` path: `apply_config`
  regenerates the on-disk env file (which carries only `:env_file`
  bindings) and restarts the VM in place, but the bundle was previously
  re-sealed *only* on `swap_start_new`. Without this, a bundle-secret edit
  (e.g. build_agent's `DEPLOY_KEY_*`) never converged to a running VM —
  every restart/reboot re-delivered the snapshot frozen at the last full
  deploy.

  Rebuilds the bundle from current bindings and writes it to the consumed
  token row(s) for `(slug, artifact_hash, server_name)` via `:reseal`,
  which leaves `token_hash` untouched — the VM still holds that plaintext
  on `/run/ops/boot-token`, and its idempotent re-fetch picks up the new
  bundle on the apply_config restart (and on any later reboot, closing the
  "rebuild resurrects the stale bundle" gap).

  Idempotent and best-effort: no consumed token (pre-bundle / never-booted)
  is a no-op `:ok`; any failure is logged and swallowed so it never blocks
  config convergence.
  """
  @spec reseal_for_replica(String.t(), String.t(), String.t(), String.t() | nil) :: :ok
  def reseal_for_replica(slug, artifact_hash, server_name, config_hash \\ nil)
      when is_binary(slug) and is_binary(artifact_hash) and is_binary(server_name) do
    # B-34: apply_config reseals and then restarts the app, both inside the
    # reconciler dispatch's transaction. The VM re-fetches before that
    # transaction commits, so the reseal commits on its own first.
    caller_in_txn? = OpsCenter.Repo.in_transaction?()

    result =
      outside_transaction(fn ->
        own_txn? = caller_in_txn? and not OpsCenter.Repo.in_transaction?()
        do_reseal_for_replica(slug, artifact_hash, server_name, config_hash, own_txn?)
      end)

    # B-34: an error, not a warning and :ok. apply_config restarts the VM
    # right after; on a failed reseal that restart would read stale secrets,
    # so the caller stops and retries instead.
    case result do
      :ok ->
        :ok

      {:error, reason} ->
        reason = with({:reseal_failed, inner} <- reason, do: inner)

        Logger.error("Secrets.reseal_for_replica failed slug=#{slug} server=#{server_name} reason=#{inspect(reason)}")

        {:error, {:reseal_failed, reason}}
    end
  end

  defp do_reseal_for_replica(slug, artifact_hash, server_name, config_hash, own_txn?) do
    case VmBootToken.delivery_tokens_for_replica(slug, artifact_hash, server_name, authorize?: false) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        case rows
             |> Enum.map(&reseal_row(&1, config_hash, own_txn?))
             |> Enum.reject(&(&1 == :ok)) do
          [] -> :ok
          [{:error, reason} | _] -> {:error, {:reseal_failed, reason}}
        end

      {:error, reason} ->
        Logger.warning(
          "Secrets.reseal_for_replica read failed slug=#{slug} server=#{server_name} own_txn=#{own_txn?} reason=#{inspect(reason)}"
        )

        {:error, {:reseal_failed, {:read, reason}}}
    end
  end

  @doc """
  B-339: does THIS VM hold a re-boot credential — a consumed token row for
  `(slug, artifact_hash, server_name, vm_name)`?

  A running VM re-presents `/run/ops/boot-token` on every BEAM start, and only a
  consumed row answers that again (`consume_token/2`). A VM without one — e.g.
  every VM whose row the pre-B-1549 pruner deleted — 401s on its next restart.
  Matched on `vm_name`, not just the replica triple: two placements of one
  project on one host share `(slug, artifact_hash, server_name)`, so a sibling's
  consumed row must not mask this VM's missing one.

  A failed read answers `false` so callers err toward minting — an extra token is
  harmless; a missing one leaves an app dead.
  """
  @spec delivery_token_present?(String.t(), String.t(), String.t(), String.t()) :: boolean()
  def delivery_token_present?(slug, artifact_hash, server_name, vm_name)
      when is_binary(slug) and is_binary(artifact_hash) and is_binary(server_name) and is_binary(vm_name) do
    case VmBootToken.delivery_tokens_for_replica(slug, artifact_hash, server_name, authorize?: false) do
      {:ok, rows} -> Enum.any?(rows, &(&1.vm_name == vm_name))
      {:error, _} -> false
    end
  end

  # own_txn?: the write commits on its own, before the caller's transaction
  # ends (B-34). false inside a transaction means a VM restarted in that
  # transaction can still read the previous bundle.
  defp reseal_row(%VmBootToken{} = row, config_hash, own_txn?) do
    with {:ok, sealed, bundle} <- rebuild_sealed_bundle(row, config_hash),
         {:ok, _} <- VmBootToken.reseal(row, %{sealed_bundle: sealed}, authorize?: false) do
      Logger.info(
        "Secrets.reseal_for_replica slug=#{row.slug} server=#{row.server_name} vm=#{row.vm_name} hash=#{short(row.artifact_hash)} keys=#{map_size(bundle)} own_txn=#{own_txn?}"
      )

      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "Secrets.reseal_for_replica reseal failed slug=#{row.slug} vm=#{row.vm_name} reason=#{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # B-091: rebuild a row's sealed bundle from the project's CURRENT bindings.
  # Preserves the row's artifact_hash; CONFIG_HASH defaults to the value
  # already carried in the existing bundle unless an explicit one is given
  # (apply_config passes the new desired_config_hash). Returns the sealed
  # blob and the plaintext bundle (for log/test introspection).
  @spec rebuild_sealed_bundle(struct(), String.t() | nil) ::
          {:ok, binary(), map()} | {:error, term()}
  defp rebuild_sealed_bundle(%VmBootToken{} = row, config_hash) do
    with {:ok, project} <- load_project(row.project_id),
         {:ok, prev} <- unseal(row.sealed_bundle) do
      bundle =
        EnvBuilder.bundle_secrets_map(project, row.server_name,
          artifact_hash: row.artifact_hash,
          config_hash: config_hash || Map.get(prev, "CONFIG_HASH")
        )

      case seal(bundle) do
        {:ok, sealed} -> {:ok, sealed, bundle}
        {:error, _} = err -> err
      end
    end
  rescue
    e -> {:error, {:rebuild_bundle, Exception.message(e)}}
  end

  # Helper for refresh_boot_token: fold a freshly re-sealed bundle into the
  # rotation attrs, or leave them unchanged (keeping the existing bundle) if
  # the re-seal fails — liveness over freshness.
  defp maybe_reseal(attrs, %VmBootToken{} = row) do
    case rebuild_sealed_bundle(row, nil) do
      {:ok, sealed, _bundle} ->
        Map.put(attrs, :sealed_bundle, sealed)

      {:error, reason} ->
        Logger.warning(
          "Secrets.refresh_boot_token reseal failed slug=#{row.slug} vm=#{row.vm_name} reason=#{inspect(reason)} — rotating with existing bundle"
        )

        attrs
    end
  end

  defp load_project(project_id) do
    case Ash.get(Project, project_id, authorize?: false) do
      {:ok, project} -> {:ok, project}
      {:error, reason} -> {:error, {:project_not_found, reason}}
    end
  end

  ## Sealing

  defp seal(bundle) when is_map(bundle) do
    case Jason.encode(bundle) do
      {:ok, json} -> {:ok, Vault.encrypt!(json)}
      {:error, reason} -> {:error, {:json_encode, reason}}
    end
  rescue
    e -> {:error, {:cloak_encrypt, Exception.message(e)}}
  end

  defp unseal(sealed) when is_binary(sealed) do
    with {:ok, json} <- Vault.decrypt(sealed),
         {:ok, bundle} <- Jason.decode(json) do
      {:ok, bundle}
    else
      {:error, reason} -> {:error, {:unseal, reason}}
    end
  end

  defp generate_token do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  # B-042: hash the bearer token for storage/lookup. The plaintext token
  # is never persisted — only this SHA-256 hex digest is stored.
  defp hash_token(token) when is_binary(token) do
    :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
  end

  defp short(nil), do: "—"
  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)
end

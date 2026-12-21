defmodule OpsCenter.VictoriaLogs.SelectPassword do
  @moduledoc """
  B-5113: how the VictoriaLogs select password reaches the control plane.

  The store (`:9429`) only answers select with basic auth; its password is
  the inventory vault's `vault_victorialogs_select_password`. Ansible's
  `victorialogs` role posts it to `POST /api/internal/victorialogs/select-password`
  after configuring the store, and `deliver/2` does the rest:

    1. checks it against the store, so a holder of the shared internal token
       cannot plant a password that is not the store's (a rejected value is
       never written);
    2. leaves everything alone when the secret already holds it (no config
       change, so no restart);
    3. otherwise stores it encrypted as `ops_center/victorialogs_select_password`
       and binds `VICTORIALOGS_SELECT_PASSWORD` on the control plane
       (`via: :env_file`). The config hash changes and the reconciler restarts
       the control plane once to load it. A vault rotation takes the same path.

  `prepare_control_plane/1` imports the same secret from an Ansible-written
  env before adoption.
  """

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.VictoriaLogs.Client

  require Ash.Query

  @service "ops_center"
  @key "victorialogs_select_password"
  @env_key "VICTORIALOGS_SELECT_PASSWORD"

  @doc "Where the password lives: `{service, key, env var}`."
  def location, do: {@service, @key, @env_key}

  @doc """
  Check, store and bind `password`. Options: `verify:` (a 1-arity function
  returning `:ok` or `{:error, _}`; defaults to `Client.verify_select_password/1`,
  or the `:victorialogs_select_password_verify` app env in tests).
  """
  @spec deliver(String.t() | nil, keyword()) ::
          {:ok, :stored | :unchanged}
          | {:error,
             :empty
             | :rejected_by_store
             | {:store_unavailable, term()}
             | {:bound_elsewhere, String.t()}
             | term()}
  def deliver(password, opts \\ [])

  def deliver(password, _opts) when not is_binary(password) or password == "", do: {:error, :empty}

  def deliver(password, opts) do
    verify = Keyword.get_lazy(opts, :verify, &default_verify/0)

    with :ok <- check_binding(),
         :ok <- verify_with(verify, password) do
      if current() == {:ok, password} do
        {:ok, :unchanged}
      else
        with :ok <- store(password),
             :ok <- bind() do
          {:ok, :stored}
        end
      end
    end
  end

  defp default_verify do
    Application.get_env(
      :ops_center,
      :victorialogs_select_password_verify,
      &Client.verify_select_password/1
    )
  end

  defp verify_with(verify, password) do
    case verify.(password) do
      :ok -> :ok
      {:error, :rejected} -> {:error, :rejected_by_store}
      {:error, {:store_unavailable, _} = unavailable} -> {:error, unavailable}
      {:error, other} -> {:error, {:store_unavailable, other}}
    end
  end

  defp current do
    case Secret.get_by_service_and_key(@service, @key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: enc}} when is_binary(enc) -> OpsCenter.Vault.decrypt(enc)
      _ -> :none
    end
  end

  defp store(password) do
    case Secret.set_secret(@service, @key, password, "VictoriaLogs select password (B-5113)", authorize?: false) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp existing_binding do
    ContainerBinding
    |> Ash.Query.filter(project_slug == @service and env_var_name == @env_key)
    |> Ash.read_one(authorize?: false)
  end

  # Refuse before writing anything when the env var is bound to another secret.
  defp check_binding do
    case existing_binding() do
      {:ok, nil} -> :ok
      {:ok, %{secret_service: @service, secret_key: @key}} -> :ok
      {:ok, %{secret_service: s, secret_key: k}} -> {:error, {:bound_elsewhere, "#{s}/#{k}"}}
      {:error, _} = error -> error
    end
  end

  defp bind do
    case existing_binding() do
      {:ok, nil} ->
        with {:ok, _} <-
               ContainerBinding.create_binding(
                 %{
                   project_slug: @service,
                   env_var_name: @env_key,
                   secret_service: @service,
                   secret_key: @key,
                   via: :env_file,
                   description: "VictoriaLogs select password, delivered by Ansible (B-5113)"
                 },
                 authorize?: false
               ),
             do: :ok

      {:ok, _ours} ->
        :ok

      {:error, _} = error ->
        error
    end
  end
end

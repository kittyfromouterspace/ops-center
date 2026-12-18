defmodule OpsCenter.Domain.ContainerSecretResolver do
  @moduledoc """
  Resolves container bindings into environment variable maps.

  Given a project slug, fetches all active bindings, looks up the
  corresponding secret for each, decrypts it, and returns a map of
  `%{"ENV_VAR_NAME" => "decrypted_value"}`.
  """

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret

  require Logger

  @doc """
  Resolves all active bindings for the given project slug into a map
  of environment variable name => decrypted secret value.
  """
  def resolve(project_slug) do
    bindings = ContainerBinding.list_for_project!(project_slug, authorize?: false)
    {resolved, skipped} = resolve_bindings(bindings)

    if skipped != [] do
      Logger.warning(
        "ContainerSecretResolver: #{project_slug} — #{length(skipped)} binding(s) failed: " <>
          Enum.map_join(skipped, ", ", fn {var, reason} -> "#{var} (#{reason})" end)
      )
    end

    if resolved == %{} and bindings != [] do
      Logger.error("ContainerSecretResolver: #{project_slug} — all #{length(bindings)} binding(s) failed to resolve")
    end

    resolved
  end

  @doc """
  Resolves active bindings split by delivery path.

  Returns `{env_file_map, bundle_map}` where:
  - `env_file_map` — bindings with `via: :env_file` (written to disk)
  - `bundle_map` — bindings with `via: :bundle` (sealed into VmBootToken, never on disk)
  """
  @spec resolve_split(String.t()) ::
          {%{optional(String.t()) => String.t()}, %{optional(String.t()) => String.t()}}
  def resolve_split(project_slug) do
    bindings = ContainerBinding.list_for_project!(project_slug, authorize?: false)
    {env_file_bindings, bundle_bindings} = Enum.split_with(bindings, &(&1.via != :bundle))
    {resolved_ef, skipped_ef} = resolve_bindings(env_file_bindings)
    {resolved_b, skipped_b} = resolve_bindings(bundle_bindings)

    skipped = skipped_ef ++ skipped_b

    if skipped != [] do
      Logger.warning(
        "ContainerSecretResolver: #{project_slug} — #{length(skipped)} binding(s) failed: " <>
          Enum.map_join(skipped, ", ", fn {var, reason} -> "#{var} (#{reason})" end)
      )
    end

    {resolved_ef, resolved_b}
  end

  @doc """
  B-2524: resolve only the named bindings of a project — for a caller that needs
  a few credentials (the object-store probe) and should not decrypt the rest.
  """
  @spec resolve_only(String.t(), [String.t()]) :: %{optional(String.t()) => String.t()}
  def resolve_only(project_slug, env_var_names) do
    project_slug
    |> ContainerBinding.list_for_project!(authorize?: false)
    |> Enum.filter(&(&1.env_var_name in env_var_names))
    |> resolve_bindings()
    |> elem(0)
  end

  @doc """
  Lists all bindings for a project with a `has_value` indicator showing
  whether the referenced secret currently exists and can be resolved.
  """
  def list_with_status(project_slug) do
    bindings = ContainerBinding.list_for_project!(project_slug, authorize?: false)

    Enum.map(bindings, fn binding ->
      has_value =
        case Secret.get_by_service_and_key(
               binding.secret_service,
               binding.secret_key,
               authorize?: false,
               not_found_error?: false
             ) do
          {:ok, %{is_active: true}} -> true
          _ -> false
        end

      Map.put(binding, :has_value, has_value)
    end)
  end

  defp resolve_bindings(bindings) do
    Enum.reduce(bindings, {%{}, []}, fn binding, {resolved, skipped} ->
      case Secret.get_by_service_and_key(
             binding.secret_service,
             binding.secret_key,
             authorize?: false,
             not_found_error?: false
           ) do
        {:ok, %{encrypted_value: encrypted, is_active: true}} when not is_nil(encrypted) ->
          case OpsCenter.Vault.decrypt(encrypted) do
            {:ok, value} ->
              {Map.put(resolved, binding.env_var_name, value), skipped}

            {:error, reason} ->
              {resolved, [{binding.env_var_name, "decrypt failed: #{inspect(reason)}"} | skipped]}

            other ->
              {resolved, [{binding.env_var_name, "decrypt returned: #{inspect(other)}"} | skipped]}
          end

        {:ok, %{is_active: false}} ->
          {resolved, [{binding.env_var_name, "secret inactive"} | skipped]}

        {:ok, %{encrypted_value: nil}} ->
          {resolved, [{binding.env_var_name, "secret has nil encrypted_value"} | skipped]}

        {:ok, nil} ->
          {resolved,
           [
             {binding.env_var_name, "secret not found: #{binding.secret_service}/#{binding.secret_key}"}
             | skipped
           ]}

        {:error, reason} ->
          {resolved, [{binding.env_var_name, "lookup error: #{inspect(reason)}"} | skipped]}

        other ->
          {resolved, [{binding.env_var_name, "unexpected: #{inspect(other)}"} | skipped]}
      end
    end)
  end
end

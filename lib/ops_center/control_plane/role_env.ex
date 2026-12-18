defmodule OpsCenter.ControlPlane.RoleEnv do
  @moduledoc """
  The guest-contract names for a VM's application role and capability overlay.

  Every guest receives its role as `APP_ROLE` and its additive capabilities as
  `APP_CAPS` (comma-separated). A deployment migrating from older,
  application-specific names can dual-emit them while its apps move over:

      config :ops_center, :legacy_role_env,
        role: ["OLD_APP_ROLE"],
        caps: ["OLD_APP_CAPS"]

  The legacy lists default to empty, so nothing extra is emitted.
  """

  @role "APP_ROLE"
  @caps "APP_CAPS"

  @doc "The generic role variable name."
  def role_key, do: @role

  @doc "The generic capabilities variable name."
  def caps_key, do: @caps

  @doc "Configured legacy role variable names (default `[]`)."
  def legacy_role_names, do: legacy(:role)

  @doc "Configured legacy capabilities variable names (default `[]`)."
  def legacy_caps_names, do: legacy(:caps)

  @doc "Put `role` under `APP_ROLE` (+ legacy names). `nil` is a no-op."
  def put_role(env, role, opts \\ []), do: put(env, @role, role, Keyword.get(opts, :legacy_names, legacy_role_names()))

  @doc "Put the caps CSV under `APP_CAPS` (+ legacy names). `nil` is a no-op."
  def put_caps(env, caps, opts \\ []), do: put(env, @caps, caps, Keyword.get(opts, :legacy_names, legacy_caps_names()))

  @doc "Read a role from a project config map: `APP_ROLE`, then legacy names."
  def role_from_config(config, opts \\ [])
  def role_from_config(nil, _opts), do: nil

  def role_from_config(config, opts) when is_map(config) do
    names = [@role | Keyword.get(opts, :legacy_names, legacy_role_names())]
    Enum.find_value(names, &Map.get(config, &1))
  end

  defp put(env, _key, nil, _legacy), do: env

  defp put(env, key, value, legacy), do: Enum.reduce([key | legacy], env, &Map.put(&2, &1, value))

  defp legacy(kind) do
    :ops_center
    |> Application.get_env(:legacy_role_env, [])
    |> Keyword.get(kind, [])
  end
end

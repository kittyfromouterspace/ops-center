defmodule OpsCenter.ControlPlane.BundleMigration do
  @moduledoc """
  Which `ContainerBinding`s the bundle migration (B-024) moves from the env
  file to the sealed boot bundle: active, `via: :env_file`, a sensitive name,
  not boot-critical, and not a binding of the control plane.

  The control plane (`ops_center`) is the issuer of sealed bundles and fetches
  none: `EnvBuilder.issuer_bindings/3` puts its `:bundle` bindings back into
  its env file, and `Release.Bootstrap` and `VictoriaLogs.SelectPassword`
  create them `via: :env_file` on purpose. Flipping them changed nothing it
  should, and on every release start the attempt was rolled back and logged
  as eight errors (B-11).

  Pure. Used by `Release.migrate_bindings_to_bundle/0` (every `bin/migrate`)
  and `mix opscenter.migrate_bindings_to_bundle`.
  """

  @issuer "ops_center"

  @sensitive ~r/_KEY$|_SECRET$|_PASSWORD$|_TOKEN$|_SIGNING_|CLOAK|PRIVATE_KEY/i

  # Needed before or to fetch the bundle, or not secrets at all.
  @never ~w(OPS_CENTER_URL VM_CALLBACK_URL RELEASE_COOKIE RELEASE_DISTRIBUTION
            RELEASE_NODE SERVER_NAME ARTIFACT_HASH CONFIG_HASH HEARTBEAT_TOKEN)

  @doc "Should this binding move to the bundle?"
  @spec candidate?(map()) :: boolean()
  def candidate?(%{} = b) do
    b.via == :env_file and b.is_active == true and b.project_slug != @issuer and
      b.env_var_name not in @never and Regex.match?(@sensitive, b.env_var_name)
  end

  @doc "The bindings that should move to the bundle."
  @spec candidates([map()]) :: [map()]
  def candidates(bindings), do: Enum.filter(bindings, &candidate?/1)
end

defmodule OpsCenter.ControlPlane.Reconciler.Actuators.Noop do
  @moduledoc """
  No-op `Reconciler.Actuator` — the default. Logs what it *would* do and
  returns `:ok` without touching anything.

  Used in shadow mode (where the Loop never calls it) and as a safety
  default in environments where a real actuator hasn't been wired up
  yet. With this default, flipping `:reconciler_mode` to `:authoritative`
  produces a stream of `:ok` actuator outcomes without any real
  infrastructure mutation — useful for testing the persist/broadcast
  side of the cutover before pointing the actuator at Fusebox.
  """

  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  require Logger

  @impl true
  def apply_version(%{project: project, server: server, decision: decision}) do
    Logger.info(
      "Actuators.Noop apply_version project=#{slug(project)} server=#{name(server)} desired=#{short(decision.desired_version)}"
    )

    :ok
  end

  @impl true
  def apply_config(%{project: project, server: server, decision: decision}) do
    Logger.info(
      "Actuators.Noop apply_config project=#{slug(project)} server=#{name(server)} hash=#{short(decision.desired_config_hash)}"
    )

    :ok
  end

  @impl true
  def swap_start_new(%{project: project, server: server, decision: decision}) do
    Logger.info(
      "Actuators.Noop swap_start_new project=#{slug(project)} server=#{name(server)} target=#{short(decision.desired_version)}"
    )

    :ok
  end

  @impl true
  def swap_health_check_new(%{project: project, server: server}) do
    Logger.info("Actuators.Noop swap_health_check_new project=#{slug(project)} server=#{name(server)}")

    :ok
  end

  @impl true
  def swap_haproxy_converge(%{project: project, server: server}) do
    Logger.info("Actuators.Noop swap_haproxy_converge project=#{slug(project)} server=#{name(server)}")

    :ok
  end

  @impl true
  def swap_reap(%{project: project, server: server}, target_hash) do
    Logger.info("Actuators.Noop swap_reap project=#{slug(project)} server=#{name(server)} target=#{short(target_hash)}")

    :ok
  end

  defp slug(%{slug: s}), do: s
  defp slug(_), do: "?"

  defp name(%{name: n}), do: n
  defp name(_), do: "?"

  defp short(nil), do: "—"
  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)
end

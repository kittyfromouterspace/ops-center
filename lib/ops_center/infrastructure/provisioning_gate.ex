defmodule OpsCenter.Infrastructure.ProvisioningGate do
  @moduledoc """
  B-1448 (SEC-09/SEC-10) Stage-0 containment: the host-privileged provisioning
  path (`MissionLive` "provision" → `ProvisionWorker` → `SshProvisioner`) is
  CLOSED unless an explicit, time-limited break-glass window is configured.

  Open a window by setting `PROVISIONING_BREAK_GLASS_UNTIL` (ISO8601) in the
  control plane's own env. The window expires by clock — leaving the variable
  set does not keep the path open past its timestamp.

  This deliberately does NOT repair the underlying defects (plaintext into
  `Secret.encrypted_value`, tenant-controlled `database_name` interpolated
  into privileged shell): the code is suspended, not replaced — declarative
  provisioning is the Stage-5 child. Deleting the path outright would remove a
  recovery capability before its replacement exists.
  """

  require Logger

  @spec active?(DateTime.t()) :: boolean()
  def active?(now \\ DateTime.utc_now()) do
    case break_glass_until() do
      %DateTime{} = until -> DateTime.before?(now, until)
      _ -> false
    end
  end

  @doc "The configured window, or nil when no break-glass is set."
  @spec break_glass_until() :: DateTime.t() | nil
  def break_glass_until do
    case Application.get_env(:ops_center, :provisioning_break_glass_until) do
      %DateTime{} = dt -> dt
      _ -> nil
    end
  end

  @doc """
  Write the refusal audit line. The structured warning ships to VictoriaLogs;
  there is no durable audit resource in this codebase yet.
  """
  def refuse!(surface, meta) when is_list(meta) do
    rendered =
      Enum.map_join(meta, " ", fn {k, v} -> "#{k}=#{v}" end)

    Logger.warning("ProvisioningGate: REFUSED surface=#{surface} break_glass_closed=true #{rendered}")

    :ok
  end
end

defmodule OpsCenter.Startup.MonitorBootstrap do
  @moduledoc """
  B-1466 (OTP-01): boots the per-project monitors as a supervised child with
  observable bounded retry, replacing the unsupervised `Task.start` +
  `Process.sleep(500)` in `Application.start/2` (which ran BEFORE the
  supervision tree existed, ignored `{:error, _}` results, and gave up
  permanently on a slow migration — monitors for existing projects were then
  missing until the next node restart).

  Placed AFTER `OpsCenter.Monitoring.Supervisor` in the tree, so the
  DynamicSupervisor it starts children under is guaranteed up. `restart:
  :transient` bounds the retries: a crash restarts (supervisor
  `max_restarts` caps the storm), a clean completion stops normally and
  never comes back.
  """
  use GenServer, restart: :transient

  require Logger

  def start_link(arg) do
    GenServer.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    send(self(), :bootstrap)
    {:ok, :bootstrapping}
  end

  @impl true
  def handle_info(:bootstrap, state) do
    case safe_start_all() do
      :ok ->
        Logger.info("MonitorBootstrap: per-project monitors started")
        {:stop, :normal, state}

      {:error, reason} ->
        Logger.error("MonitorBootstrap: start_all failed: #{inspect(reason)} — restarting to retry (supervisor-bounded)")

        {:stop, :shutdown, state}
    end
  end

  defp safe_start_all do
    OpsCenter.Monitoring.ProjectMonitor.start_all()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end
end

defmodule OpsCenter.BackgroundProcesses.HostRPC do
  @moduledoc """
  B-46: the host-agent calls `OpsCenter.BackgroundProcesses.Sync` makes, over
  the same Erlang distribution path the reconciler's actuator uses
  (`Fusebox.ControlPlane`). Every function returns `{:error, reason}` instead of
  raising, so one unreachable host never stops the sync of the others.
  """

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator

  @rpc_module Fusebox.ControlPlane
  @timeout 60_000

  @spec apply(String.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def apply(server, slug, vm_name, spec) do
    case call(server, :apply_processes, [slug, vm_name, spec], @timeout) do
      {:ok, :ok} -> :ok
      {:ok, {:error, _} = err} -> err
      {:ok, other} -> {:error, {:unexpected, other}}
      {:error, _} = err -> err
    end
  end

  @spec state(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def state(server, slug, vm_name) do
    case call(server, :process_state, [slug, vm_name], 20_000) do
      {:ok, {:ok, state}} when is_map(state) -> {:ok, state}
      {:ok, {:error, _} = err} -> err
      {:ok, other} -> {:error, {:unexpected, other}}
      {:error, _} = err -> err
    end
  end

  @doc "The name of the project's running VM on `server`, or `{:error, :no_vm}`."
  @spec vm_name(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def vm_name(server, slug) do
    case call(server, :project_vm, [slug], 10_000) do
      {:ok, {:ok, name}} when is_binary(name) -> {:ok, name}
      {:ok, {:error, :no_vm}} -> {:error, :no_vm}
      {:ok, other} -> {:error, {:unexpected, other}}
      {:error, _} = err -> err
    end
  end

  defp call(server, fun, args, timeout) do
    with {:ok, node} <- fusebox_node(server) do
      node
      |> :rpc.call(@rpc_module, fun, args, timeout)
      |> classify(fun)
    end
  end

  @doc """
  Turn an RPC result into `{:ok, result}` or `{:error, reason}`. A host agent
  that predates background processes answers `undef`; that becomes
  `:host_lacks_process_support`, which the sync records as a visible state
  (and the down alert names) instead of crashing or retrying blindly.
  """
  @spec classify(term(), atom()) :: {:ok, term()} | {:error, term()}
  def classify({:badrpc, {:EXIT, {:undef, [{@rpc_module, fun, _, _} | _]}}}, fun),
    do: {:error, :host_lacks_process_support}

  def classify({:badrpc, reason}, _fun), do: {:error, {:badrpc, reason}}
  def classify(result, _fun), do: {:ok, result}

  defp fusebox_node(server), do: Actuator.resolve_node(%{name: server})
end

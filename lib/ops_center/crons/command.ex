defmodule OpsCenter.Crons.Command do
  @moduledoc """
  B-44: ask a server's host agent to run a command cron's argv in one VM
  (`Fusebox.ControlPlane.run_cron_command/3`).

  Exactly one RPC call per target. `FirecrackerManager.fusebox_rpc/5`
  reconnects and calls again on `:nodedown`, which is right for idempotent
  calls and wrong here: the first call may have started the command. So this
  checks the connection first (not connected: nothing was sent, the caller
  may try another replica) and then calls once.

  Results:

  - `{:ran, %{exit_code:, timed_out:, interrupted:, duration_ms:}}`: the
    command ran (successfully or not).
  - `{:not_started, reason}`: nothing ran: the host agent is not connected,
    refused before running (invalid spec, no such VM, SSH could not open a
    session), or is too old to know command crons.
  - `{:lost, reason}`: the command may have run (connection lost, RPC
    timeout). Final.
  """

  alias OpsCenter.Infrastructure.FirecrackerManager

  @type target :: %{ip: String.t(), server_name: String.t() | nil}
  @type result :: {:ran, map()} | {:not_started, term()} | {:lost, term()}

  @doc """
  Run `spec` (`%{argv:, timeout_s:}`) for `slug` in the VM at `target.ip`.
  Options (tests): `:node_for`, `:connected?`, `:rpc`.
  """
  @spec call(target(), String.t(), map(), pos_integer(), keyword()) :: result()
  def call(%{ip: ip, server_name: server}, slug, spec, timeout_ms, opts \\ []) do
    node_for = Keyword.get(opts, :node_for, &FirecrackerManager.fusebox_node/1)
    connected? = Keyword.get(opts, :connected?, &connected?/1)
    rpc = Keyword.get(opts, :rpc, &:rpc.call/5)

    node = if is_binary(server), do: node_for.(server)

    if node && connected?.(node) do
      interpret(rpc.(node, Fusebox.ControlPlane, :run_cron_command, [slug, ip, spec], timeout_ms))
    else
      {:not_started, :host_unreachable}
    end
  end

  defp connected?(node) do
    _ = FirecrackerManager.ensure_connected(node)
    node in Node.list()
  end

  @doc "Pure: classify a raw RPC result."
  @spec interpret(term()) :: result()
  def interpret({:ok, %{} = ran}), do: {:ran, ran}
  def interpret({:error, {:not_started, reason}}), do: {:not_started, reason}
  def interpret({:error, {:lost, reason}}), do: {:lost, reason}

  def interpret({:badrpc, {:EXIT, {:undef, [{Fusebox.ControlPlane, :run_cron_command, _, _} | _]}}}),
    do: {:not_started, :host_agent_too_old}

  def interpret({:badrpc, :timeout}), do: {:lost, :rpc_timeout}
  def interpret({:badrpc, :nodedown}), do: {:lost, :host_connection_lost}
  def interpret({:badrpc, reason}), do: {:lost, reason}
  def interpret(other), do: {:lost, {:unexpected, other}}
end

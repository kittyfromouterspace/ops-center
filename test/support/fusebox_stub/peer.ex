defmodule OpsCenter.Test.FuseboxStub.Peer do
  @moduledoc """
  Spins up a real Erlang peer node that looks like a Fusebox host
  for the actuator integration test.

  Responsibilities:

    * Make the test BEAM distributed (`:net_kernel.start/2`) the
      first time we're called. The actuator's `:rpc.call/5`
      requires the caller node to be alive; an undistributed BEAM
      can't RPC at all.
    * Start a peer node via `:peer.start_link/1` using the
      `connection: :standard_io` alternative control channel so
      boot notification flows over stdio (avoids a fragile
      distribution-handshake-during-boot dependency we hit on
      sandboxed CI).
    * Push the `Fusebox.ControlPlane` stub bytecode onto the peer
      via `:code.load_binary/3` so `:rpc.call(peer, …)` resolves
      a module on the peer.
    * Stash the recorder pid on the peer in `:persistent_term`
      so the stub can forward calls back to the parent without
      depending on the `:fusebox_stub` OTP application being loaded.

  All cleanup runs through the peer's monitor: when the parent
  process goes down, `:peer.start_link/1` kills the peer node
  automatically. We also call `:peer.stop/1` from `on_exit` for
  promptness.
  """

  @stub_modules [Fusebox.ControlPlane]

  @doc """
  Start a peer node carrying the Fusebox stub.

  `recorder` is the pid (on the parent) that the stub will forward
  calls to.

  Returns `{:ok, node, peer_pid}`.
  """
  @spec start(pid(), keyword()) :: {:ok, node(), pid()}
  def start(recorder, opts \\ []) when is_pid(recorder) do
    ensure_distributed!()

    cookie = Keyword.get(opts, :cookie, :fusebox_stub_cookie)

    Node.set_cookie(cookie)

    # Force `:peer` to launch with the same `erl` from the running
    # ERTS rather than whatever `progname` happens to be (under
    # `mix test` it's `elixir`, which doesn't accept the peer
    # arguments). `:code.root_dir/0` plus the active ERTS version
    # gives us the canonical `erl` binary for this VM.
    erl_exec =
      Path.join([:code.root_dir(), "erts-#{:erlang.system_info(:version)}", "bin", "erl"])

    [_self_name, parent_host] = String.split(Atom.to_string(Node.self()), "@", parts: 2)

    # Unique-per-test peer name so we never collide with any
    # `fusebox@…` already running on this host (dev VMs).
    name = Keyword.get(opts, :name, "fusebox_stub_#{System.unique_integer([:positive])}")

    {:ok, peer_pid, node} =
      :peer.start_link(%{
        name: String.to_atom(name),
        host: String.to_charlist(parent_host),
        longnames: not String.contains?(parent_host, "."),
        connection: :standard_io,
        wait_boot: 30_000,
        exec: String.to_charlist(erl_exec),
        args: [~c"-setcookie", Atom.to_charlist(cookie)]
      })

    # Make sure the peer agrees on the cookie. (`-setcookie` covers
    # it, but redundancy is cheap and the alternative is a silent
    # `:pang`.)
    true = :rpc.call(node, :erlang, :set_cookie, [node, cookie])

    # Push the stub module bytecode to the peer.
    Enum.each(@stub_modules, fn mod ->
      {^mod, bin, file} = :code.get_object_code(mod)
      {:module, ^mod} = :rpc.call(node, :code, :load_binary, [mod, file, bin])
    end)

    # Tell the stub on the peer where to forward calls. Stored in
    # :persistent_term so the peer doesn't have to load any extra
    # app.
    :ok =
      :rpc.call(node, :persistent_term, :put, [
        :fusebox_stub_recorder,
        {recorder, Node.self()}
      ])

    {:ok, node, peer_pid}
  end

  @doc """
  Stop a peer node started by `start/2`.
  """
  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(peer_pid) when is_pid(peer_pid) do
    try do
      :peer.stop(peer_pid)
    catch
      _, _ -> :ok
    end

    :ok
  end

  ## Distribution bring-up

  defp ensure_distributed! do
    if Node.alive?() do
      :ok
    else
      # Use a per-OS-process-unique parent name so we don't collide
      # with anything else in EPMD. Shortnames first; fall back to
      # longnames against 127.0.0.1 if the host can't resolve its
      # own short hostname.
      name = String.to_atom("ops_center_actuator_test_#{:os.getpid()}")

      case :net_kernel.start(name, %{name_domain: :shortnames}) do
        {:ok, _} ->
          :ok

        {:error, _} ->
          {:ok, _} =
            :net_kernel.start(:"#{name}@127.0.0.1", %{name_domain: :longnames})

          :ok
      end
    end
  end
end

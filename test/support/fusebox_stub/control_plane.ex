defmodule Fusebox.ControlPlane do
  @moduledoc """
  Test stub of `Fusebox.ControlPlane` used by the actuator integration
  test.

  Defined under `test/support/` so it only exists in `:test` builds.
  Its job is to be loadable on a peer Erlang node and forward every
  call back to a recording process on the parent (test) node — that's
  how the test asserts the args that crossed the wire and what the
  resulting RPC return value was.

  On the peer the call shape is:

      Fusebox.ControlPlane.apply_version(slug, hash, config_hash, opts)
      Fusebox.ControlPlane.apply_config(slug, config_hash, opts)

  Both forward to the recorder pid stashed in `:persistent_term` on
  the peer. The recorder dictates the return value (`:ok`, `{:error,
  _}`, or `{:sleep, ms, then}` to simulate a long-running call that
  times out — the stub sleeps `ms` and then returns `then`).

  ## Why a separate module file (and not an anonymous test fixture)

  `:rpc.call` resolves the module by name on the *peer*. The module
  must therefore exist as a real .beam loadable into the peer's code
  server. We compile it under `test/support/` (already in mix's
  `:test` elixirc_paths) and ship its bytecode to the peer via
  `:code.load_binary/3`.
  """

  @spec apply_version(String.t(), String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def apply_version(slug, artifact_hash, config_hash, opts) do
    forward({:apply_version, slug, artifact_hash, config_hash, opts})
  end

  @spec apply_config(String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def apply_config(slug, config_hash, opts) do
    forward({:apply_config, slug, config_hash, opts})
  end

  defp forward(call) do
    # Recorder coords are stored in :persistent_term on the peer at
    # setup time. We use :persistent_term (rather than Application
    # env) so we don't have to .load the :fusebox_stub OTP app on the
    # peer — the term lives in the VM, not in the application
    # controller.
    case :persistent_term.get(:fusebox_stub_recorder, :undefined) do
      {pid, _node} when is_pid(pid) ->
        ref = make_ref()
        send(pid, {:fusebox_stub_call, self(), ref, call})

        receive do
          {:fusebox_stub_reply, ^ref, {:sleep, ms, then}} ->
            # Use :timer.sleep (Erlang stdlib) rather than Process.sleep
            # (Elixir Kernel) so this code runs unmodified on a peer
            # node that has only Erlang stdlib loaded.
            :timer.sleep(ms)
            then

          {:fusebox_stub_reply, ^ref, reply} ->
            reply
        after
          # Hard ceiling so a missing reply can't hang the peer forever.
          # The test should always reply quickly; this is just defensive.
          30_000 -> {:error, :stub_no_reply}
        end

      _ ->
        {:error, :stub_not_configured}
    end
  end
end

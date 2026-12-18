defmodule Mix.Tasks.OpsCenter.LintVmArgs do
  @shortdoc "Asserts rel/env.sh.eex gates -heart to daemon/start (manifest §5.1 #18)"

  @moduledoc """
  Manifest §5.1 #18 standing rule: every BEAM-based project deployed via
  this infrastructure MUST have Erlang heart enabled for daemon mode.

  Since 2026-05-11, `-heart` is gated to `daemon*`/`start*` commands in
  `rel/env.sh.eex` rather than baked unconditionally into `rel/vm.args.eex`.
  Unconditional `-heart` in vm.args caused phantom-respawn loops: transient
  BEAMs from `eval`/`migrate` inherited the flag, and their clean exit
  fired HEART_COMMAND 5s later, racing the legitimate daemon.

  This task verifies:
    1. `rel/vm.args.eex` does NOT contain unconditional `-heart`
    2. `rel/env.sh.eex` exists and gates `-heart` to daemon/start

  Wired into the gate so a regression cannot silently land.

  Usage:

      mix ops_center.lint_vm_args

  Exits 0 if all checks pass, 1 otherwise.
  """

  use Mix.Task

  @vm_args_path "rel/vm.args.eex"
  @env_sh_path "rel/env.sh.eex"

  @impl Mix.Task
  def run(_args) do
    cond do
      not File.exists?(@vm_args_path) ->
        Mix.shell().error("lint_vm_args: missing #{@vm_args_path}")
        exit({:shutdown, 1})

      not File.exists?(@env_sh_path) ->
        Mix.shell().error("lint_vm_args: missing #{@env_sh_path}. Heart must be gated in env.sh.eex, not vm.args.eex.")

        exit({:shutdown, 1})

      has_unconditional_heart?() ->
        Mix.shell().error("""
        lint_vm_args: #{@vm_args_path} contains unconditional `-heart`.

        Since 2026-05-11, `-heart` must be gated to daemon*/start* commands
        in #{@env_sh_path}, NOT baked into #{@vm_args_path}. Unconditional
        `-heart` causes phantom-respawn loops: transient BEAMs from
        eval/migrate inherit the flag, and their clean exit fires
        HEART_COMMAND 5s later, racing the legitimate daemon.

        Remove `-heart` from #{@vm_args_path} and ensure #{@env_sh_path}
        gates it to daemon*/start* commands.
        """)

        exit({:shutdown, 1})

      not env_sh_gates_heart?() ->
        Mix.shell().error("""
        lint_vm_args: #{@env_sh_path} does not gate `-heart` to daemon/start.

        Must contain a case statement matching daemon*|start* that appends
        `-heart` to ELIXIR_ERL_OPTIONS. See manifest §5.1 #18.
        """)

        exit({:shutdown, 1})

      true ->
        Mix.shell().info("lint_vm_args: ok — heart gated to daemon/start in #{@env_sh_path}")
        :ok
    end
  end

  defp has_unconditional_heart? do
    case File.read(@vm_args_path) do
      {:ok, content} ->
        content
        |> String.split("\n")
        |> Enum.map(&strip_comment/1)
        |> Enum.map(&String.trim/1)
        |> Enum.any?(&(&1 == "-heart"))

      _ ->
        false
    end
  end

  defp env_sh_gates_heart? do
    case File.read(@env_sh_path) do
      {:ok, content} ->
        String.contains?(content, "-heart") and
          String.contains?(content, "daemon*|start*")

      _ ->
        false
    end
  end

  defp strip_comment(line) do
    case String.split(line, "#", parts: 2) do
      [code | _] -> code
      _ -> line
    end
  end
end

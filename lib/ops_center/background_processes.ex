defmodule OpsCenter.BackgroundProcesses do
  @moduledoc """
  B-46: pure logic for declared background processes. `OpsCenter.BackgroundProcesses.Sync`
  uses it to work out what each VM should run, and `OpsCenter.Domain.ProcessControl`
  uses the Laravel queue-worker builder.

  - `spec_for/3`: the spec one server's VM gets (the host agent re-validates it).
  - `decide_one/4`: where a `replicas: :one` process runs; it never moves without
    proof that it stopped where it was (at most one runner beats availability).
  - `queue_worker_argv/1`: Forge-style `php artisan queue:work …` from fields.
  """

  @doc """
  The spec for `server_name`: every non-paused process, `replicas: :one` only on
  its assigned server. `config_hash` is the VM's app config hash, so an env
  change restarts the processes (they read /etc/app.env at start).
  """
  @spec spec_for([map()], String.t(), String.t() | nil) :: %{
          hash: String.t(),
          config_hash: String.t() | nil,
          processes: [map()]
        }
  def spec_for(procs, server_name, config_hash) do
    processes =
      procs
      |> Enum.reject(& &1.paused)
      |> Enum.filter(&(&1.replicas == :all or &1.assigned_server == server_name))
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn p ->
        %{
          name: p.name,
          argv: p.argv,
          run_user: p.run_user,
          working_dir: p.working_dir,
          processes: p.processes,
          replicas: p.replicas,
          start_seconds: p.start_seconds,
          stop_seconds: p.stop_seconds,
          stop_signal: to_string(p.stop_signal),
          gen: p.gen
        }
      end)

    config_hash = sanitize_config_hash(config_hash)

    hash =
      :sha256
      |> :crypto.hash(:erlang.term_to_binary({processes, config_hash}))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    %{hash: hash, config_hash: config_hash, processes: processes}
  end

  defp sanitize_config_hash(h) when is_binary(h) do
    if h =~ ~r/\A[0-9A-Za-z]{1,64}\z/, do: h
  end

  defp sanitize_config_hash(_), do: nil

  @doc """
  Decide where a `replicas: :one` process runs.

  - `serving`: servers with a serving replica of the project, in no particular order;
  - `targets`: the project's `target_servers`, in preference order;
  - `confirm_stopped`: called only for an assigned server that no longer serves;
    returns `:stopped` (the process provably does not run there: stopped, or the
    project's VM is gone), `:running` or `:unreachable`.

  Returns `:keep`, `{:assign, server}` or `{:assign, nil}` (stopped, and no
  serving server to move to).
  """
  @spec decide_one(map(), [String.t()], [String.t()], (String.t() ->
                                                         :stopped | :running | :unreachable)) ::
          :keep | {:assign, String.t() | nil}
  def decide_one(proc, serving, targets, confirm_stopped) do
    preferred = Enum.find(targets, &(&1 in serving)) || Enum.min(serving, fn -> nil end)

    cond do
      proc.paused and is_nil(proc.assigned_server) ->
        :keep

      is_nil(proc.assigned_server) ->
        if preferred, do: {:assign, preferred}, else: :keep

      proc.assigned_server in serving ->
        :keep

      true ->
        case confirm_stopped.(proc.assigned_server) do
          :stopped -> {:assign, preferred}
          _running_or_unreachable -> :keep
        end
    end
  end

  # --- Laravel queue-worker builder (Forge's "Queue worker" form) --------------

  @int_flags [
    backoff: "--backoff",
    sleep: "--sleep",
    rest: "--rest",
    timeout: "--timeout",
    tries: "--tries",
    memory: "--memory",
    max_time: "--max-time",
    max_jobs: "--max-jobs"
  ]

  @token ~r/\A[A-Za-z0-9_.:,-]{1,128}\z/
  @wrapper ~r/\A[A-Za-z0-9_.\/-]{1,128}\z/

  @doc """
  Build `php artisan queue:work …` from a map of Forge's queue-worker fields:
  `connection`, `queue`, `backoff`, `sleep`, `rest`, `timeout`, `tries`,
  `memory`, `max_time`, `max_jobs`, `force`, and `wrapper` (a command put in
  front, e.g. the runtime's exec wrapper that fetches bundle secrets).
  Returns `{:ok, argv}` or `{:error, message}`.
  """
  @spec queue_worker_argv(map()) :: {:ok, [String.t()]} | {:error, String.t()}
  def queue_worker_argv(fields) when is_map(fields) do
    f = Map.new(fields, fn {k, v} -> {to_string(k), v} end)

    known =
      ~w(connection queue force wrapper) ++ Enum.map(@int_flags, fn {k, _} -> to_string(k) end)

    with [] <- Map.keys(f) -- known,
         {:ok, wrapper} <- opt_token(f["wrapper"], @wrapper, "wrapper"),
         {:ok, conn} <- opt_token(f["connection"], @token, "connection"),
         {:ok, queue} <- opt_token(f["queue"], @token, "queue"),
         {:ok, ints} <- int_flags(f),
         :ok <- bool(f["force"]) do
      argv =
        List.wrap(wrapper) ++
          ["php", "artisan", "queue:work"] ++
          List.wrap(conn) ++
          if(queue, do: ["--queue=#{queue}"], else: []) ++
          ints ++ if(f["force"] == true, do: ["--force"], else: [])

      {:ok, argv}
    else
      unknown when is_list(unknown) ->
        {:error, "unknown queue_worker field(s): #{Enum.join(unknown, ", ")}"}

      {:error, _} = err ->
        err
    end
  end

  def queue_worker_argv(_), do: {:error, "queue_worker must be a map of fields"}

  @doc "The `timeout` of a queue-worker field map, if any (for the stop_seconds warning)."
  @spec queue_worker_timeout(map() | nil) :: integer() | nil
  def queue_worker_timeout(nil), do: nil
  def queue_worker_timeout(f), do: Map.get(f, "timeout") || Map.get(f, :timeout)

  defp opt_token(nil, _re, _f), do: {:ok, nil}

  defp opt_token(v, re, f) when is_binary(v) do
    if v =~ re, do: {:ok, v}, else: {:error, "queue_worker #{f}: letters, digits and _.:,- only"}
  end

  defp opt_token(_, _, f), do: {:error, "queue_worker #{f} must be a string"}

  defp int_flags(f) do
    Enum.reduce_while(@int_flags, {:ok, []}, fn {k, flag}, {:ok, acc} ->
      case f[to_string(k)] do
        nil ->
          {:cont, {:ok, acc}}

        n when is_integer(n) and n >= 0 and n <= 1_000_000 ->
          {:cont, {:ok, acc ++ ["#{flag}=#{n}"]}}

        _ ->
          {:halt, {:error, "queue_worker #{k} must be a non-negative integer"}}
      end
    end)
  end

  defp bool(nil), do: :ok
  defp bool(b) when is_boolean(b), do: :ok
  defp bool(_), do: {:error, "queue_worker force must be true or false"}
end

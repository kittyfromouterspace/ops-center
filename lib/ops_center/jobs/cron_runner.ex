defmodule OpsCenter.Jobs.CronRunner do
  @moduledoc """
  B-21: run one slot of a project cron: over HTTP (`:http`), or as a
  declared command in a VM through its host agent (`:command`, B-44).

  1. **Claim the slot.** Insert a `CronRun` with identity (cron, slot,
     trigger). A row that already exists means another job had this slot (a
     duplicate enqueue across a leader change, or a retry): stop, unless this
     is a retry of a failed attempt or the earlier attempt died mid-run.
  2. **Overlap.** With `overlap: :skip`, a slot whose previous run is still
     in flight (younger than its timeout) is recorded as `skipped_overlap`.
  3. **Target.** `OpsCenter.Crons.Targets.for_project/1`: fresh, HTTP-serving
     replicas on any host, freshest first. None → `no_replica` (the
     CronNoReplica alert's input).
  4. **Secret.** `secret_env` names one of the project's own bindings; it is
     resolved server-side (`ContainerSecretResolver.resolve_only/2`) and sent
     as `Authorization: Bearer …`, or raw in a custom `auth_header`. Never
     logged, never stored.
  5. **Send.** Fail over to the next replica only when the request never
     reached the app (connection refused/unreachable, 502, 503). A timeout or
     any other answer may mean the job ran, so it is final: running a job
     twice is worse than recording a failure.

  6. **Commands (B-44).** Same targets. `OpsCenter.Crons.Command` calls the
     target's host agent once. Fail over only when the command did not start
     (host agent not connected or too old, the host refused). A lost result,
     an RPC timeout, a non-zero exit or a timeout is final. A run whose VM was
     stopped (a deploy) is `interrupted`: final, never retried, never run on
     the new VM. The exit code is recorded; the output never leaves the VM.

  One log line per run (`component: "cron"`, `project`, `cron`,
  `cron_status`), which `OpsCenter.VictoriaLogs.Logger` ships as fields.

  With `retry: true` a failed run returns an error, so Oban retries it (3
  attempts); the same row counts the attempts. The job must be idempotent.
  """

  use Oban.Worker, queue: :crons, max_attempts: 3

  alias OpsCenter.Crons.Command
  alias OpsCenter.Crons.Targets
  alias OpsCenter.Domain.ContainerSecretResolver
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Domain.Project

  require Ash.Query
  require Logger

  @triggers %{"schedule" => :schedule, "catch_up" => :catch_up, "manual" => :manual}
  # A run is "in flight" (blocks an overlapping slot, owns its row) for its
  # timeout plus this much; after that it is presumed dead.
  @grace_s 60
  # Only errors that prove the request never reached the app. A reset or a
  # closed connection can come after the app got the request, so they are
  # final: running a job twice is worse than one recorded failure (B-21 review).
  @failover_reasons [:econnrefused, :ehostunreach, :enetunreach, :nxdomain]
  @failover_statuses [502, 503]
  @error_max 500
  # The host agent's own SSH call waits timeout + 15 s; the RPC a bit longer.
  @command_rpc_slack_s 20

  @doc "The job for one slot; unique on (cron, slot, trigger) for two days."
  @spec job(String.t(), DateTime.t(), :schedule | :catch_up | :manual) :: Oban.Job.changeset()
  def job(cron_id, slot, trigger) do
    new(
      %{
        "cron_id" => cron_id,
        "slot_at" => slot |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        "trigger" => to_string(trigger)
      },
      unique: [
        period: 2 * 86_400,
        keys: [:cron_id, :slot_at, :trigger],
        states: [
          :available,
          :scheduled,
          :executing,
          :retryable,
          :completed,
          :discarded,
          :cancelled
        ]
      ]
    )
  end

  @impl Oban.Worker
  def timeout(%Oban.Job{args: %{"cron_id" => id}}) do
    case Ash.get(Cron, id, authorize?: false) do
      # A command's RPC waits timeout + @command_rpc_slack_s; the job must
      # outlive it, or Oban would kill the job while the command still runs.
      {:ok, %{kind: :command} = cron} -> (cron.timeout_s + @command_rpc_slack_s + 25) * 1000
      {:ok, cron} -> (cron.timeout_s + 30) * 1000
      _ -> 60_000
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"cron_id" => id, "slot_at" => slot_iso, "trigger" => trig}, attempt: attempt}) do
    with {:ok, cron} <- fetch_cron(id),
         {:ok, slot, _} <- DateTime.from_iso8601(slot_iso),
         {:ok, trigger} <- Map.fetch(@triggers, trig) do
      cron = Ash.load!(cron, :project, authorize?: false)
      now = DateTime.utc_now()

      # B-42: the app runs a check-in cron; the control plane never does.
      if cron.kind == :checkin do
        :ok
      else
        case claim(cron, slot, trigger, attempt, now) do
          {:run, run} -> execute(cron, run, attempt, now)
          :done -> :ok
        end
      end
    else
      _ -> :ok
    end
  end

  # --- claim ------------------------------------------------------------------

  defp fetch_cron(id) do
    case Ash.get(Cron, id, authorize?: false) do
      {:ok, cron} -> {:ok, cron}
      _ -> :gone
    end
  end

  defp claim(cron, slot, trigger, attempt, now) do
    case existing_run(cron, slot, trigger) do
      nil -> fresh_claim(cron, slot, trigger, attempt, now)
      run -> reclaim(cron, run, attempt, now)
    end
  end

  defp fresh_claim(cron, slot, trigger, attempt, now) do
    if cron.overlap == :skip and in_flight?(cron, slot, now) do
      _ =
        start(cron, slot, trigger, attempt, now, %{
          status: :skipped_overlap,
          finished_at: now,
          error: "previous run still in flight"
        })

      log(cron, :skipped_overlap, slot, nil, nil, nil)
      :done
    else
      case start(cron, slot, trigger, attempt, now, %{}) do
        {:ok, run} -> {:run, run}
        # Lost the insert race to a duplicate job: that one runs the slot.
        {:error, _} -> :done
      end
    end
  end

  # A row exists. Take it over only for a retry of a failed attempt, or when
  # the earlier attempt died mid-run (node restart: still :running past its
  # timeout). Otherwise the slot is already handled.
  defp reclaim(cron, run, attempt, now) do
    retrying? =
      cron.retry and run.status in [:failed, :timeout, :no_replica] and attempt > run.attempts

    dead? = run.status == :running and stale?(cron, run, now)

    if retrying? or dead? do
      {:run, CronRun.finish!(run, %{status: :running, attempts: attempt, error: nil}, authorize?: false)}
    else
      :done
    end
  end

  defp existing_run(cron, slot, trigger) do
    CronRun
    |> Ash.Query.filter(cron_id == ^cron.id and slot_at == ^slot and trigger == ^trigger)
    |> Ash.read_one!(authorize?: false)
  end

  defp in_flight?(cron, slot, now) do
    since = DateTime.shift(now, second: -(cron.timeout_s + @grace_s))

    CronRun
    |> Ash.Query.filter(cron_id == ^cron.id and status == :running and slot_at != ^slot and started_at > ^since)
    |> Ash.exists?(authorize?: false)
  end

  defp stale?(cron, run, now), do: DateTime.diff(now, run.started_at, :second) > cron.timeout_s + @grace_s

  defp start(cron, slot, trigger, attempt, now, extra) do
    CronRun.start(
      Map.merge(
        %{
          cron_id: cron.id,
          project_id: cron.project_id,
          slot_at: slot,
          trigger: trigger,
          status: :running,
          started_at: now,
          attempts: attempt
        },
        extra
      ),
      authorize?: false
    )
  end

  # --- execute ----------------------------------------------------------------

  defp execute(cron, run, attempt, started) do
    result =
      case Targets.for_project(cron.project) do
        [] ->
          %{status: :no_replica, error: "no fresh HTTP-serving replica"}

        targets when cron.kind == :command ->
          run_command(cron, targets)

        targets ->
          case auth_headers(cron) do
            {:ok, headers} -> send_to(cron, targets, headers)
            {:error, msg} -> %{status: :failed, error: msg}
          end
      end

    finished = DateTime.utc_now()

    CronRun.finish!(
      run,
      %{
        status: result.status,
        finished_at: finished,
        duration_ms: DateTime.diff(finished, started, :millisecond),
        replica: result[:replica],
        server_name: result[:server_name],
        http_status: result[:http_status],
        exit_code: result[:exit_code],
        error: bound(result[:error]),
        attempts: attempt
      },
      authorize?: false
    )

    log(
      cron,
      result.status,
      run.slot_at,
      result[:http_status],
      result[:replica],
      result[:error]
    )

    if cron.retry and result.status in [:failed, :timeout, :no_replica] and attempt < 3,
      do: {:error, "cron #{cron.name}: #{result.status}"},
      else: :ok
  end

  defp auth_headers(%{secret_env: nil}), do: {:ok, []}

  defp auth_headers(%{secret_env: env, project: project} = cron) do
    case ContainerSecretResolver.resolve_only(project.slug, [env]) do
      %{^env => value} when is_binary(value) and value != "" ->
        if String.downcase(cron.auth_header) == "authorization",
          do: {:ok, [{"authorization", "Bearer " <> value}]},
          else: {:ok, [{String.downcase(cron.auth_header), value}]}

      _ ->
        {:error, "secret binding #{env} is not set or not active on #{project.slug}"}
    end
  end

  defp send_to(cron, targets, headers) do
    Enum.reduce_while(targets, nil, fn target, _acc ->
      case request(cron, target, headers) do
        {:next, result} -> {:cont, result}
        {:final, result} -> {:halt, result}
      end
    end)
  end

  defp request(cron, %{ip: ip, port: port, server_name: server}, headers) do
    base = %{replica: ip, server_name: server}

    opts =
      [
        method: cron.method,
        url: "http://#{ip}:#{port}#{cron.path}",
        headers: [{"user-agent", "opscenter-cron"} | headers],
        receive_timeout: cron.timeout_s * 1000,
        connect_options: [timeout: 5_000],
        retry: false,
        redirect: false,
        decode_body: false
      ] ++ Application.get_env(:ops_center, :cron_http_opts, [])

    case Req.request(opts) do
      {:ok, %{status: status}} when status in @failover_statuses ->
        {:next,
         Map.merge(base, %{
           status: :failed,
           http_status: status,
           error: "HTTP #{status} from every replica tried"
         })}

      # The response body is never kept: an app may echo personal data, and
      # these lines are shipped to VictoriaLogs (B-21 review, GDPR).
      {:ok, %{status: status}} when status in 200..299 ->
        {:final, Map.merge(base, %{status: :succeeded, http_status: status})}

      {:ok, %{status: status}} ->
        {:final, Map.merge(base, %{status: :failed, http_status: status, error: "HTTP #{status}"})}

      {:error, %{reason: :timeout}} ->
        {:final, Map.merge(base, %{status: :timeout, error: "no answer within #{cron.timeout_s}s"})}

      {:error, %{reason: reason}} when reason in @failover_reasons ->
        {:next, Map.merge(base, %{status: :failed, error: "transport: #{reason} on every replica tried"})}

      {:error, e} ->
        {:final, Map.merge(base, %{status: :failed, error: "transport: #{Exception.message(e)}"})}
    end
  end

  # --- commands (B-44) ----------------------------------------------------------

  defp run_command(cron, targets) do
    spec = %{argv: cron.command, timeout_s: cron.timeout_s}
    timeout_ms = (cron.timeout_s + @command_rpc_slack_s) * 1000
    call = Application.get_env(:ops_center, :cron_command_call, &Command.call/4)

    Enum.reduce_while(targets, nil, fn target, _acc ->
      base = %{replica: target.ip, server_name: target.server_name}

      case call.(target, cron.project.slug, spec, timeout_ms) do
        {:not_started, reason} ->
          {:cont,
           Map.merge(base, %{
             status: :failed,
             error: "not started on any replica: #{short(reason)}"
           })}

        {:lost, reason} ->
          {:halt,
           Map.merge(base, %{
             status: :failed,
             error: "result lost after the start: #{short(reason)}"
           })}

        {:ran, ran} ->
          {:halt, Map.merge(base, ran_result(cron, ran))}
      end
    end)
  end

  # Only the exit code and flags are read: anything else the host might send
  # (output) is ignored, never stored or logged.
  defp ran_result(_cron, %{interrupted: true} = ran),
    do: %{status: :interrupted, exit_code: ran[:exit_code], error: "interrupted: the VM was stopped"}

  defp ran_result(cron, %{timed_out: true} = ran),
    do: %{status: :timeout, exit_code: ran[:exit_code], error: "killed after #{cron.timeout_s}s"}

  defp ran_result(_cron, %{exit_code: 0}), do: %{status: :succeeded, exit_code: 0}

  defp ran_result(_cron, %{exit_code: code}) when is_integer(code),
    do: %{status: :failed, exit_code: code, error: "exit #{code}"}

  defp ran_result(_cron, _), do: %{status: :failed, error: "no exit code"}

  defp short(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp short(reason), do: reason |> inspect(limit: 5, printable_limit: 80) |> String.slice(0, 120)

  defp bound(nil), do: nil
  defp bound(msg), do: String.slice(msg, 0, @error_max)

  defp log(cron, status, slot, http_status, replica, detail) do
    project = if match?(%Project{}, cron.project), do: cron.project.slug
    level = if status == :succeeded, do: :info, else: :warning

    Logger.log(
      level,
      "cron #{cron.name} #{status} slot=#{DateTime.to_iso8601(slot)}" <>
        if(http_status, do: " http=#{http_status}", else: "") <>
        if(replica, do: " replica=#{replica}", else: "") <>
        if(detail, do: " #{detail}", else: ""),
      component: "cron",
      project: project,
      cron: cron.name,
      cron_status: status
    )
  end
end

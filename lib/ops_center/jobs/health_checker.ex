defmodule OpsCenter.Jobs.HealthChecker do
  @moduledoc """
  Polls the in-VM `/health` endpoint of each live replica every minute.

  Each project exposes a `OpsCenter.Runtime.HealthPlug` endpoint returning BEAM
  stats, cluster connectivity, and custom checks. Results are upserted into the
  `HealthCheck` resource and broadcast via PubSub for real-time dashboards.

  ## Source of truth (B-147)

  This is the **internal** app-level health signal — distinct from, and
  complementary to, the host-side `Fusebox.HeartbeatPump` (which reports VM
  *presence*: `health=:ok` while a `firecracker` process exists, even if the app
  inside is crash-looping) and the genuinely-external B-118 probe (which only
  sees public endpoints). The in-VM `/health` is the only signal that reflects
  whether the app *itself* is serving, from inside.

  Replicas to probe come from **`ReplicaState`** (the live, heartbeat-sourced
  inventory at `observed_ip`), NOT the legacy `Project.status`/`Vm` tables the
  reconciler world abandoned — reading those froze this job on 2026-05-27. We
  probe the freshest-heartbeat replica per project that reports an `observed_ip`.

  ## When the direct request cannot get through (B-86)

  The request goes from this VM straight to the replica. That path is not always
  open: for a replica on the same host the frames pass the guest-to-guest
  firewall (`table bridge guest_l2`, role `nftables`), which opens only a fixed
  list of app ports to the control plane. An app on another port never sees the
  SYN and the request times out, although the app is serving.

  The host agent asks the same question from the host, over the bridge, on the
  VM's own port (`Fusebox.AppLivenessProbe`), and reports the answer as
  `ReplicaState.app_probe_status`. So a request that fails at connection level
  is checked against that reading for the SAME replica: a current `ok` makes the
  row `:passing` (the output names the path), anything else leaves it
  `:critical`. A direct answer, good or bad, is always used as it is.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.Domain.AppReachability
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @http_timeout 5_000

  # A replica must have heartbeat at least this fresh to be worth probing — a
  # long-silent replica's observed_ip is likely stale (VM gone). ~5 missed
  # in-VM heartbeats of slack.
  @replica_fresh_seconds 300

  @impl Oban.Worker
  def perform(_job) do
    replicas = Ash.read!(ReplicaState, authorize?: false)

    if Enum.empty?(replicas) do
      Logger.debug("HealthChecker: no replicas to probe")
    else
      project_by_id = Map.new(Ash.read!(Project, authorize?: false), &{&1.id, &1})
      # B-1050: `Placements.http_serving?/3` is keyed on the server NAME while a
      # replica carries only `server_id`, so the names have to come along.
      server_name_by_id = server_names()
      now = DateTime.utc_now()

      replicas
      |> Enum.group_by(& &1.project_id)
      |> Enum.each(fn {project_id, project_replicas} ->
        case Map.get(project_by_id, project_id) do
          nil ->
            :ok

          # B-126: a `:heartbeat`-strategy project (e.g. build_agent, a pull-mode
          # builder) has NO inbound HTTP server — its health signal IS the
          # heartbeat, not `/health`. HTTP-probing it would always report a
          # misleading `:critical`. Skip it; ReplicaState health is its truth.
          %{health_check_strategy: :heartbeat} ->
            :ok

          project ->
            check_project(project, project_replicas, server_name_by_id, now)
        end
      end)
    end

    :ok
  end

  defp check_project(project, replicas, server_name_by_id, now) do
    probeable =
      replicas
      |> Enum.filter(&probeable?(&1, now))
      # B-1050: probe something that can actually ANSWER over HTTP.
      #
      # This used to take the freshest-heartbeat replica of the project, with no
      # regard for its role, so under a composition the target was whichever VM
      # happened to heartbeat last. example_app runs six placements — web x2 serve
      # HTTP, ingest/compute/build/parse do not — and the project's only health
      # check had landed on `example-app-build` at 172.20.7.44:4000, which has
      # no HTTP server. It sat `econnrefused` continuously.
      #
      # A check that cannot pass by construction is worse than no check: it is
      # permanently red, nobody can act on it, and it teaches everyone to skip
      # the row. On the day this was found, a genuinely dead compute node went
      # unnoticed for 90 minutes on the same project. It was also unstable —
      # the target moved between roles as heartbeats reordered, so the check's
      # meaning changed on its own.
      #
      # The B-126 guard above catches a project that is entirely `:heartbeat`,
      # but it reads the PROJECT's strategy and cannot express "web serves HTTP,
      # parse does not" (the B-872 shape: a project-level flag meeting composed
      # placements). `Placements.http_serving?/3` already resolves exactly that,
      # placement override before project fallback; it simply was not asked.
      |> Enum.filter(&http_serving?(project, &1, server_name_by_id))
      |> Enum.sort_by(&heartbeat_unix/1, :desc)

    case probeable do
      [] ->
        Logger.debug("HealthChecker: #{project.slug} has no fresh HTTP-serving replica with an IP")

        return_no_vms(project)

      [replica | _] ->
        result = project |> check_vm_health(replica.observed_ip) |> with_host_probe(replica, now)
        persist_result(project, result)
    end
  end

  # Unresolvable placement or server falls back to the PROJECT's strategy, which
  # is what `Placements.http_serving?/3` does with a nil placement. That keeps an
  # ordinary single-placement `:http` project byte-identical to the old
  # behaviour, and means a lookup failure degrades to probing rather than to
  # silently checking nothing.
  @doc false
  def http_serving?(project, replica, server_name_by_id) do
    case Map.get(server_name_by_id, replica.server_id) do
      name when is_binary(name) ->
        Placements.http_serving?(project, name, Map.get(replica, :placement_name) || "default")

      _ ->
        project.health_check_strategy in [:http, "http"]
    end
  rescue
    e ->
      Logger.debug("HealthChecker: http_serving? fallback for #{project.slug}: #{Exception.message(e)}")

      project.health_check_strategy in [:http, "http"]
  end

  defp server_names do
    Map.new(Ash.read!(Server, authorize?: false), &{&1.id, &1.name})
  rescue
    e ->
      Logger.warning("HealthChecker: could not read servers: #{Exception.message(e)}")
      %{}
  end

  defp probeable?(%{observed_ip: ip, last_heartbeat_at: %DateTime{} = ts}, now) when is_binary(ip) and ip != "" do
    DateTime.diff(now, ts, :second) <= @replica_fresh_seconds
  end

  defp probeable?(_, _), do: false

  defp heartbeat_unix(%{last_heartbeat_at: %DateTime{} = ts}), do: DateTime.to_unix(ts, :microsecond)

  defp heartbeat_unix(_), do: 0

  defp check_vm_health(project, ip) do
    port = project.port || 4000
    health_path = project.health_path || "/health"
    url = "http://#{ip}:#{port}#{health_path}"

    start_time = System.monotonic_time(:millisecond)

    try do
      case http_get(url) do
        {:ok, %{status: status, body: body}} when status in 200..299 ->
          duration = System.monotonic_time(:millisecond) - start_time

          case Jason.decode(body) do
            {:ok, data} ->
              %{
                status: :passing,
                output: "HTTP #{status} in #{duration}ms",
                response_time_ms: duration,
                metadata: data,
                vm_ip: ip
              }

            {:error, _} ->
              %{
                status: :passing,
                output: "HTTP #{status} in #{duration}ms (non-JSON)",
                response_time_ms: duration,
                metadata: %{},
                vm_ip: ip
              }
          end

        {:ok, %{status: 503, body: body}} ->
          duration = System.monotonic_time(:millisecond) - start_time

          data =
            body
            |> Jason.decode()
            |> case do
              {:ok, d} -> d
              _ -> %{}
            end

          %{
            status: :warning,
            output: "HTTP 503 (degraded) in #{duration}ms",
            response_time_ms: duration,
            metadata: data,
            vm_ip: ip
          }

        {:ok, %{status: status}} ->
          duration = System.monotonic_time(:millisecond) - start_time

          %{
            status: :critical,
            output: "HTTP #{status} in #{duration}ms",
            response_time_ms: duration,
            metadata: %{},
            vm_ip: ip
          }

        {:error, reason} ->
          %{
            status: :critical,
            output: "Connection failed: #{inspect(reason)}",
            response_time_ms: nil,
            metadata: %{},
            vm_ip: ip,
            # B-86: no answer at all, so the host probe may know better.
            direct_error: inspect(reason)
          }
      end
    rescue
      e ->
        %{
          status: :critical,
          output: "Error: #{Exception.message(e)}",
          response_time_ms: nil,
          metadata: %{},
          vm_ip: ip
        }
    end
  end

  @doc """
  B-86: settle a direct request that got no answer with the host agent's own
  probe of the same replica. Results that carry no `:direct_error` (the app
  answered, whatever it said) pass through untouched.

  Only a CURRENT reading counts (`AppReachability.probe_fresh_seconds/0`): the
  pump stops sending the field once its reading is old, so `app_probe_at` stops
  advancing and an `ok` from before the app died cannot keep the row green.
  """
  def with_host_probe(%{direct_error: reason} = result, replica, now) do
    result = Map.delete(result, :direct_error)

    case current_host_probe(replica, now) do
      {"ok", age} ->
        %{
          result
          | status: :passing,
            output:
              "App answered the host probe #{age}s ago; the direct request failed " <>
                "(#{reason}): no open path from the control plane to this replica",
            metadata: %{
              "source" => "host_probe",
              "host_probe_age_s" => age,
              "direct_error" => reason
            }
        }

      {status, age} ->
        %{result | output: result.output <> " (host probe: #{status} #{age}s ago)"}

      nil ->
        result
    end
  end

  def with_host_probe(result, _replica, _now), do: result

  defp current_host_probe(replica, now) do
    with status when is_binary(status) <- Map.get(replica, :app_probe_status),
         %DateTime{} = at <- Map.get(replica, :app_probe_at),
         age = DateTime.diff(now, at, :second),
         true <- age <= AppReachability.probe_fresh_seconds() do
      {status, max(age, 0)}
    else
      _ -> nil
    end
  end

  defp return_no_vms(project) do
    persist_result(project, %{
      status: :critical,
      output: "No running VMs",
      response_time_ms: nil,
      metadata: %{}
    })
  end

  defp persist_result(project, result) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    attrs = %{
      name: "#{project.slug}/health",
      check_type: :http,
      status: result.status,
      output: result.output,
      checked_at: now,
      response_time_ms: result.response_time_ms,
      metadata: result.metadata,
      project_id: project.id
    }

    case HealthCheck.upsert_app_health(attrs, authorize?: false) do
      {:ok, check} ->
        Broadcaster.broadcast(:health, project.id, %{
          project_id: project.id,
          project_slug: project.slug,
          status: result.status,
          response_time_ms: result.response_time_ms,
          metadata: result.metadata,
          checked_at: now
        })

        # Tier 1 monitoring foundation (proposal §5.1) — feed real-time
        # SLI A (public availability proxy until external probes land in
        # Tier 2 F). `response_time_ms` may be nil when the request never
        # completed; guard with a default so downstream histogram code
        # doesn't have to.
        :telemetry.execute(
          [:ops_center, :health_check, :checked],
          %{response_time_ms: result.response_time_ms || 0},
          %{
            project_id: project.id,
            project_slug: project.slug,
            status: result.status,
            vm_ip: Map.get(result, :vm_ip)
          }
        )

        check

      {:error, error} ->
        Logger.warning("HealthChecker: failed to persist for #{project.slug}: #{inspect(error)}")
    end
  end

  defp http_get(url) do
    # Use :httpc from OTP — no external HTTP client dependency needed
    request = {~c"#{url}", []}
    http_opts = [timeout: @http_timeout, connect_timeout: @http_timeout]
    opts = [body_format: :binary]

    case :httpc.request(:get, request, http_opts, opts) do
      {:ok, {{_version, status, _reason}, _headers, body}} ->
        {:ok, %{status: status, body: body}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

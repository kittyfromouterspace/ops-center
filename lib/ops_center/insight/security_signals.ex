defmodule OpsCenter.Insight.SecuritySignals do
  @moduledoc """
  B-2484: the ops_center-side watcher for host security context that Fusebox
  does not ship as security events — the inputs of the benign_change hint:

    * sshd `Accepted publickey` → an `:access` signal (source IP + key
      fingerprint — PUBLIC key material, safe to store);
    * Ansible runs (syslog tag `ansible-ansible.legacy.*`) → a `:change`
      signal, so `change_proximity` and the benign hint see "was it us?";
    * sshd auth-failure bursts per source IP (the original scope's auth
      part): ≥ `@auth_burst_min` failures from one IP on one host in the
      window → a `:security` signal (`ssh_auth_failure_burst`), 1 h cooldown
      per (host, ip).

  Every 10 min, leader-only, over VictoriaLogs (injectable client, B-1465
  pattern — the log pipeline double-ships each line under the node tag AND
  the bare-IP tag, so entries dedupe on time + host + message first,
  B-2181's rule). Best-effort throughout: a failed query or a failed emit is
  logged and retried next tick.
  """

  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.VictoriaLogs.Client, as: VictoriaLogsClient

  require Ash.Query

  @window_min 10
  @auth_burst_min 10
  @auth_burst_cooldown_s 3600

  @doc "One scan. Returns the number of signals emitted."
  @spec scan(DateTime.t()) :: non_neg_integer()
  def scan(now \\ DateTime.utc_now()) do
    {:ok, entries, _errors} =
      victoria_logs().query_cluster("*", start: "#{@window_min}m", limit: 5_000)

    entries = dedupe(entries)

    count_access(entries, now) + count_ansible(entries, now) + count_auth_bursts(entries, now)
  end

  # B-2181: the log pipeline ships each line twice (node tag + bare IP).
  defp dedupe(entries) do
    Enum.uniq_by(entries, &{&1["_time"], &1["host"] || &1["node"] || &1["hostname"], &1["_msg"]})
  end

  defp host_of(entry), do: entry["hostname"] || entry["host"] || entry["node"]

  # --- sshd accepted publickey -------------------------------------------------

  @accepted ~r/Accepted publickey for (\S+) from (\S+) port \d+ ssh2: \S+ (SHA256:\S+)/

  defp count_access(entries, now) do
    entries
    |> Enum.filter(&String.contains?(&1["_msg"] || "", "Accepted publickey"))
    |> Enum.map(fn entry ->
      case Regex.run(@accepted, entry["_msg"] || "") do
        [_, user, ip, fp] -> Signals.emit(Signals.ssh_access(host_of(entry), fp, ip, user, now))
        _ -> []
      end
    end)
    |> Enum.count(&(&1 == :ok))
  end

  # --- ansible runs ------------------------------------------------------------

  @ansible ~r/ansible-ansible\.legacy\./

  defp count_ansible(entries, now) do
    entries
    |> Enum.filter(&Regex.match?(@ansible, &1["_msg"] || ""))
    |> Enum.group_by(&host_of/1)
    |> Enum.reduce(0, fn {host, _lines}, n ->
      if host && fresh?("ansible:#{host}", :exact, now) do
        # One change signal per host per window: the run is the change, not
        # each module invocation.
        Signals.emit(%{
          kind: :change,
          source_ref: "ansible:#{host}",
          entities: ["server:#{host}"],
          facts: %{"change" => "ansible", "phase" => "started"},
          observed_at: DateTime.truncate(now, :second)
        })

        n + 1
      else
        n
      end
    end)
  end

  # --- sshd auth-failure bursts --------------------------------------------------

  @failed ~r/(?:Failed password|Invalid user \S+|Failed publickey) for (?:invalid user )?\S+ from (\S+)/

  defp count_auth_bursts(entries, now) do
    entries
    |> Enum.filter(
      &(String.contains?(&1["_msg"] || "", "Failed password") or
          String.contains?(&1["_msg"] || "", "Invalid user"))
    )
    |> Enum.flat_map(fn entry ->
      case Regex.run(@failed, entry["_msg"] || "") do
        [_, ip] -> [{host_of(entry), ip}]
        _ -> []
      end
    end)
    |> Enum.frequencies()
    |> Enum.filter(fn {_pair, count} -> count >= @auth_burst_min end)
    |> Enum.reduce(0, fn {{host, ip}, count}, n ->
      if host && fresh?("security:sshd:#{host}:#{ip}", :prefix, now) do
        Signals.emit(%{
          kind: :security,
          source_ref: "security:sshd:#{host}:#{ip}:#{DateTime.to_unix(DateTime.truncate(now, :second))}",
          entities: ["server:#{host}", "sshd:ssh_auth_failure_burst", "source_ip:#{ip}"],
          facts: %{
            "source" => "sshd",
            "rule" => "ssh_auth_failure_burst",
            "severity" => "warning",
            "message" => "#{count} auth failures from #{ip} in #{@window_min}m",
            "source_ip" => ip,
            "burst_count" => count
          },
          observed_at: DateTime.truncate(now, :second)
        })

        n + 1
      else
        n
      end
    end)
  end

  defp fresh?(ref, :exact, now) do
    Signal
    |> Ash.Query.filter(source_ref == ^ref)
    |> fresh_since(now)
  end

  defp fresh?(ref, :prefix, now) do
    Signal
    |> Ash.Query.filter(fragment("?::text LIKE ?", source_ref, ^"#{ref}%"))
    |> fresh_since(now)
  end

  defp fresh_since(query, now) do
    query
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:observed_at])
    |> Ash.read!(authorize?: false)
    |> case do
      [] -> true
      [last] -> DateTime.diff(now, last.observed_at) >= @auth_burst_cooldown_s
    end
  rescue
    _ -> true
  end

  defp victoria_logs, do: Application.get_env(:ops_center, :victoria_logs_client, VictoriaLogsClient)
end

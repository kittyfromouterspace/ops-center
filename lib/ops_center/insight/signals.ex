defmodule OpsCenter.Insight.Signals do
  @moduledoc """
  B-2479: the single writer of `OpsCenter.Insight.Signal`, plus the pure
  builders that turn an alert or a log finding into a signal.

  `emit/1` NEVER raises and never returns an error the caller has to handle: it
  sits on `Monitoring.dispatch/2` and `LogAnalysis.Scanner`, and a signal is an
  observation ABOUT those paths, so failing to record one must not change what
  they do. Failures are logged and dropped.

  The builders are public and pure so the entity tagging is testable without a
  database, and so the correlator's fixtures (B-2480) are built by the same code
  that builds prod signals.
  """

  alias OpsCenter.Insight.Signal

  require Logger

  @doc "Record one signal. Best-effort: returns `:ok` whatever happens."
  @spec emit(map() | nil) :: :ok
  def emit(nil), do: :ok

  def emit(%{kind: _} = attrs) do
    if enabled?() do
      case Signal.create(attrs, authorize?: false) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("Insight.Signals.emit failed kind=#{attrs.kind}: #{inspect(reason)}")
      end
    end

    :ok
  rescue
    e ->
      Logger.warning("Insight.Signals.emit raised kind=#{inspect(attrs[:kind])}: #{Exception.message(e)}")

      :ok
  end

  # Off-switch for the whole signal store (`config :ops_center, :insight_signals, false`).
  defp enabled?, do: Application.get_env(:ops_center, :insight_signals, true) != false

  @doc """
  Project ids → slugs, in one read. Best-effort (`[]` on any failure): a signal
  with fewer entity refs is still a signal.
  """
  @spec project_slugs([String.t() | nil]) :: [String.t()]
  def project_slugs(ids) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        []

      ids ->
        require Ash.Query

        OpsCenter.Domain.Project
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:slug])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, projects} -> projects |> Enum.map(& &1.slug) |> Enum.sort()
          _ -> []
        end
    end
  rescue
    _ -> []
  end

  @doc """
  The signal for an alert opening an EPISODE (first firing, or re-firing after a
  resolve). A still-firing alert re-upserted on the next tick is not a new
  observation, so the caller only emits on the transition.

  `project_slugs` are the owner + affected projects the caller already resolved
  through `Monitoring.Attribution`.
  """
  @spec alert_fired(map(), [String.t()]) :: map()
  def alert_fired(alert, project_slugs \\ []) do
    %{
      kind: :alert_fired,
      source_ref: "alerts:#{alert.id}",
      entities: alert_entities(alert, project_slugs),
      facts: alert_facts(alert),
      observed_at: Map.get(alert, :first_failed_at) || DateTime.utc_now()
    }
  end

  @doc "The signal for an alert episode closing."
  @spec alert_resolved(map(), [String.t()]) :: map()
  def alert_resolved(alert, project_slugs \\ []) do
    duration =
      case {Map.get(alert, :first_failed_at), Map.get(alert, :resolved_at)} do
        {%DateTime{} = a, %DateTime{} = b} -> DateTime.diff(b, a, :second)
        _ -> nil
      end

    %{
      kind: :alert_resolved,
      source_ref: "alerts:#{alert.id}",
      entities: alert_entities(alert, project_slugs),
      facts: alert |> alert_facts() |> put_if("duration_s", duration),
      observed_at: Map.get(alert, :resolved_at) || DateTime.utc_now()
    }
  end

  @doc "The signal for a NEW log finding (the scanner's create path)."
  @spec log_finding(map(), String.t() | nil) :: map()
  def log_finding(finding, project_slug \\ nil) do
    meta = Map.get(finding, :metadata) || %{}

    entities =
      ["rule:#{finding.rule_name}"]
      |> add_ref("project", project_slug)
      |> add_ref("scope", Map.get(finding, :scope_key))
      |> add_ref("server", meta["server"])

    facts =
      %{
        "rule" => to_string(finding.rule_name),
        "severity" => to_string(finding.severity)
      }
      |> put_if("category", finding |> Map.get(:category) |> stringify())
      |> put_if("ratio", number(meta["ratio"] || meta["spike_ratio"]))
      |> put_if("count", number(meta["count"] || meta["error_count"]))

    %{
      kind: :log_finding,
      source_ref: "log_findings:#{finding.id}",
      entities: entities,
      facts: facts,
      observed_at: Map.get(finding, :detected_at) || DateTime.utc_now()
    }
  end

  @doc """
  Entity refs for an alert: the alert's own identity, every attributed project,
  the server it names, and — for dependency/host advisories — the package and
  advisory, which is what lets the correlator collapse one advisory across N
  projects into one situation.
  """
  @spec alert_entities(map(), [String.t()]) :: [String.t()]
  def alert_entities(alert, project_slugs) do
    meta = Map.get(alert, :metadata) || %{}

    ["alert_type:#{alert.alert_type}"]
    |> Kernel.++(Enum.map(project_slugs, &"project:#{&1}"))
    |> add_ref("project", meta["project_slug"])
    |> add_ref("server", meta["server"] || server_from_scope(alert))
    # B-2624: Patroni names the member, not the server.
    |> Kernel.++(Enum.map(patroni_servers(alert, meta), &"server:#{&1}"))
    |> add_ref("package", package_ref(alert, meta))
    # B-2494: a database-path alert names its database(s), so db_shared and the
    # entity timeline can find it.
    |> Kernel.++(Enum.map(database_names(meta), &"database:#{&1}"))
    |> Kernel.++(Enum.map(advisory_ids(meta), &"advisory:#{&1}"))
    |> Enum.uniq()
  end

  defp database_names(meta) do
    [meta["databases"], meta["database"], meta["database_name"]]
    |> List.flatten()
    |> Enum.filter(&(is_binary(&1) and &1 not in ["", "unknown"]))
  end

  @doc "Every advisory id an alert's metadata names (ghsa_id, advisory_ids, cves)."
  @spec advisory_ids(map()) :: [String.t()]
  def advisory_ids(meta) when is_map(meta) do
    [meta["ghsa_id"], meta["advisory_ids"], meta["cves"]]
    |> List.flatten()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  def advisory_ids(_), do: []

  defp alert_facts(alert) do
    meta = Map.get(alert, :metadata) || %{}

    %{
      "alert_type" => to_string(alert.alert_type),
      "severity" => to_string(alert.severity)
    }
    |> put_if("category", alert |> Map.get(:category) |> stringify())
    |> put_if("service_name", Map.get(alert, :service_name))
    |> put_if("tier", meta["tier"])
    |> put_if("shadow", meta["shadow"])
    |> put_if("cvss_score", number(meta["cvss_score"]))
    |> put_if("cvss_rating", meta["cvss_rating"])
    |> put_if("in_execution_path", meta["in_execution_path"])
  end

  # `dep_vulnerable` scopes are `<project>/<package>@<version>`; `host_vulnerable`
  # scopes are `host/<server>/<package>@<version>`.
  defp package_ref(%{alert_type: type, service_name: name}, meta) when is_binary(name) do
    cond do
      type in [:dep_vulnerable, "dep_vulnerable"] -> name |> String.split("/") |> List.last()
      type in [:host_vulnerable, "host_vulnerable"] -> name |> String.split("/") |> List.last()
      is_binary(meta["package_name"]) -> meta["package_name"]
      true -> nil
    end
  end

  defp package_ref(_, _), do: nil

  # B-2624: the servers a Patroni alert is about. Members are named after their
  # server: `member` (a name or a member map), a `member:`/`absent:` scope, or
  # for divergent views, the names some views list and others don't (the
  # wedged node keeps listing itself).
  defp patroni_servers(%{alert_type: type} = alert, meta)
       when type in [:patroni_member_unhealthy, "patroni_member_unhealthy"] do
    from_member =
      case meta["member"] do
        name when is_binary(name) -> [name]
        %{"member" => name} when is_binary(name) -> [name]
        %{"name" => name} when is_binary(name) -> [name]
        _ -> []
      end

    from_scope =
      case Regex.run(~r/^(?:member|absent):(server\d+)$/, Map.get(alert, :service_name) || "") do
        [_, s] -> [s]
        _ -> []
      end

    (from_member ++ from_scope ++ divergent(meta["views"]))
    |> Enum.filter(&OpsCenter.Topology.known?/1)
    |> Enum.uniq()
  end

  defp patroni_servers(_alert, _meta), do: []

  defp divergent(%{} = views) when map_size(views) > 1 do
    sets =
      Enum.map(views, fn {_ip, summary} ->
        ~r/(server\d+)=/ |> Regex.scan(to_string(summary)) |> MapSet.new(fn [_, s] -> s end)
      end)

    sets
    |> Enum.reduce(&MapSet.union/2)
    |> MapSet.difference(Enum.reduce(sets, &MapSet.intersection/2))
    |> Enum.sort()
  end

  defp divergent(_), do: []

  # Host-scoped alerts use the server name as the scope (`a compute host`) or as the
  # second segment of `host/<server>/…`.
  defp server_from_scope(%{service_name: name}) when is_binary(name) do
    case String.split(name, "/") do
      ["host", server | _] -> server
      ["server" <> _ = server | _] -> server
      _ -> nil
    end
  end

  defp server_from_scope(_), do: nil

  defp add_ref(refs, _type, nil), do: refs
  defp add_ref(refs, _type, ""), do: refs
  defp add_ref(refs, type, value), do: refs ++ ["#{type}:#{value}"]

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp stringify(nil), do: nil
  defp stringify(v), do: to_string(v)

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp number(_), do: nil

  # --- B-2484: security events ------------------------------------------------

  @doc """
  The `:security` signal for one Fusebox security event (Falco, sshd,
  fail2ban, ...) — pure, so the entity tagging is testable and a replay can
  rebuild signals from recorded events.

  Entities: the host as `server:<host>`, the typed rule as `<source>:<rule>`
  (falco, sshd, fail2ban...), and the process exepath as `exepath:<path>`
  when the event metadata carries one. Facts carry the human message and the
  SCALAR security context (severity, exepath, source_ip, fingerprint) —
  scrubbed: no credential-shaped value is ever stored (B-2484 acceptance).

  `source_ref` is `security:<source>:<host>:<received-at-epoch>` — one signal
  per event.
  """
  @spec security_event(map(), DateTime.t()) :: map()
  def security_event(event, now \\ DateTime.utc_now()) do
    host = event["host"] || "unknown"
    source = event["source"] || "unknown"
    rule = event["rule"] || "unclassified"
    meta = event["metadata"] || %{}

    entities =
      ["server:#{host}", "#{source}:#{rule}"]
      |> Kernel.++(if(meta["exepath"], do: ["exepath:#{meta["exepath"]}"], else: []))
      |> Enum.uniq()

    %{
      kind: :security,
      source_ref: "security:#{source}:#{host}:#{DateTime.to_unix(now)}",
      entities: entities,
      facts:
        scrubbed_facts(%{
          "source" => source,
          "rule" => rule,
          "severity" => event["severity"] || "info",
          "message" => String.slice(event["message"] || "", 0, 300),
          "exepath" => meta["exepath"],
          "source_ip" => meta["source_ip"] || meta["source"],
          "fingerprint" => meta["fingerprint"],
          "user" => meta["user"]
        }),
      observed_at: DateTime.truncate(now, :second)
    }
  end

  @doc """
  The `:access` signal for an sshd `Accepted publickey` line (pure): the
  operator access the benign_change hint is computed from. The fingerprint is
  PUBLIC key material (a SHA256 digest, not the key), so it may be stored; the
  source IP rides with it.

  `source_ref` is `access:<host>:<epoch>`; entities are the host and
  `ssh_key:<fingerprint>`.
  """
  @spec ssh_access(String.t(), String.t(), String.t(), String.t(), DateTime.t()) :: map()
  def ssh_access(host, fingerprint, source_ip, user, now \\ DateTime.utc_now()) do
    %{
      kind: :access,
      source_ref: "access:#{host}:#{DateTime.to_unix(now)}",
      entities: ["server:#{host}", "ssh_key:#{fingerprint}"],
      facts: %{
        "user" => user,
        "source_ip" => source_ip,
        "fingerprint" => fingerprint
      },
      observed_at: DateTime.truncate(now, :second)
    }
  end

  @doc """
  Scrub credential-shaped values out of security facts (pure). Anything whose
  KEY names a credential is dropped outright; any VALUE that looks like key
  material (a PEM body, a long base64/hex blob) is replaced with its SHA256
  fingerprint prefix.
  """
  @spec scrubbed_facts(map()) :: map()
  def scrubbed_facts(facts) when is_map(facts) do
    facts
    |> Enum.reject(fn {k, _} -> credential_key?(k) end)
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new(fn {k, v} -> {k, scrub_value(v)} end)
  end

  @credential_keys ~r/password|secret|token|private_key|privkey|passphrase|credential/i

  defp credential_key?(k), do: Regex.match?(@credential_keys, to_string(k))

  @key_material ~r/-----BEGIN|[A-Za-z0-9+\/]{60,}={0,2}|[a-f0-9]{80,}/

  defp scrub_value(v) when is_binary(v) do
    if Regex.match?(@key_material, v) do
      "sha256:" <>
        (:sha256 |> :crypto.hash(v) |> Base.encode16(case: :lower) |> binary_part(0, 16))
    else
      v
    end
  end

  defp scrub_value(v), do: v
end

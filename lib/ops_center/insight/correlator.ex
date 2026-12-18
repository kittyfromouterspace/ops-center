defmodule OpsCenter.Insight.Correlator do
  @moduledoc """
  B-2480 (agentic-soc P1): partition the open alerts into explainable
  SITUATIONS.

  Pure. Input is a list of observations (`observation/1` normalises an alert
  row or a fixture map) and an `EntityGraph`. Each rule module returns evidence
  EDGES between observations, `%{rule, from, to, numbers}`; the correlator
  takes the connected components of all edges, so every observation lands in
  exactly one situation:

    * no edge touches it → a singleton situation (rule `single`), so the queue
      the scorer ranks (B-2481) covers the whole board, not only the groups;
    * otherwise → one situation per component, carrying the edges that built it.

  Every grouping is therefore traceable: `why/1` renders the evidence edges,
  and a situation with no edges is a single alert by construction.

  v1 rules (see the rule modules): `same_advisory`, `host_fanout`.
  `change_proximity`, `db_shared` and `same_fingerprint` attach the same way.

  Shadow only: nothing reads a situation to decide severity, notification,
  routing or approval.
  """

  alias OpsCenter.Insight.Correlator.Rules
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Signals

  # v2: `change_proximity` — `:change` signals join the graph as root nodes.
  # v3 (B-2491): log findings are observations; `shared_symptom`.
  # 4: B-2494 db_shared (a database root outranks its host).
  # 5: B-2624 host_resource (a host's data-path alert + same-host ENOSPC).
  # 6: B-2500 log hosts resolve through the EntityGraph's data-driven
  #    IP → server map (ReplicaState + cluster IPs); `Topology` is only the
  #    fallback, and an unresolvable host is recorded as `unknown:<host>`.
  # 7 (B-3228): metric anomalies inherit their host's projects as blast radius.
  @version 7
  @rules [
    Rules.SameAdvisory,
    Rules.HostFanout,
    Rules.HostResource,
    Rules.DbShared,
    Rules.ChangeProximity,
    Rules.SharedSymptom,
    # B-2484: the same security rule hitting repeatedly is ONE situation.
    Rules.SecurityBurst,
    # B-2768: an IP's hourly edge rescans are ONE situation, not a new key
    # per signal (the notify-once memory must engage).
    Rules.EdgeScanBurst,
    # B-2746: the same source IP across security contexts is one situation.
    Rules.SourceCross
  ]

  def version, do: @version
  def rules, do: @rules

  @type observation :: %{
          id: String.t(),
          ref: String.t(),
          alert_type: String.t(),
          service_name: String.t() | nil,
          severity: String.t(),
          category: String.t() | nil,
          message: String.t(),
          projects: [String.t()],
          entities: [String.t()],
          metadata: map(),
          first_failed_at: DateTime.t() | nil
        }

  @doc """
  Normalise an alert into an observation. Accepts an `Alert` struct with
  `owner_slug`/`affected_slugs` supplied alongside, or a plain map (fixtures,
  JSON), atom- or string-keyed.
  """
  @spec observation(map()) :: observation()
  def observation(alert) do
    meta = get(alert, :metadata) || %{}

    # The alert's own `project_slug` counts too — entity tagging already reads
    # it (Signals.alert_entities/2), so the two must agree.
    projects =
      [get(alert, :owner_slug), meta["project_slug"] | List.wrap(get(alert, :affected_slugs))]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    # B-2486: which of those projects the alert is OWNED by / scoped to — a
    # `project:` ref on them is identity, the rest (host fan-out) is topology.
    owner_projects =
      [get(alert, :owner_slug), meta["project_slug"]]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()
      |> Enum.sort()

    base = %{
      id: to_string(get(alert, :id)),
      alert_type: to_string(get(alert, :alert_type)),
      service_name: get(alert, :service_name),
      severity: to_string(get(alert, :severity)),
      metadata: meta
    }

    %{
      id: base.id,
      ref: "alerts:#{base.id}",
      alert_type: base.alert_type,
      service_name: base.service_name,
      severity: base.severity,
      category: alert |> get(:category) |> then(&(&1 && to_string(&1))),
      message: get(alert, :message) || "",
      projects: Enum.sort(projects),
      owner_projects: owner_projects,
      entities: Signals.alert_entities(%{base | alert_type: base.alert_type}, projects),
      metadata: meta,
      first_failed_at: timestamp(get(alert, :first_failed_at)),
      # B-2493: what Ownership needs to tell "acked" from "unowned".
      status: alert |> get(:status) |> then(&(&1 && to_string(&1))),
      ack_reason: get(alert, :ack_reason),
      acknowledged_until: timestamp(get(alert, :acknowledged_until))
    }
  end

  @doc """
  B-2483: a `metric_anomaly` signal as an observation. `signal` is an
  `Insight.Signal` (or a plain map with the same keys): kind
  `:metric_anomaly`, `source_ref` `metric_anomaly:<server_id>:<type>[:window]`,
  entities `server:<name>`, facts with the baseline/threshold numbers.

  A sustained host anomaly is situation-worthy on its own, so this observation
  is `standalone: true` — it forms a `single:` situation even when no rule
  links it, and `change_proximity` can still attach a deploy to it.
  """
  def metric_anomaly_observation(signal, graph \\ nil) do
    facts = get(signal, :facts) || %{}
    entities = get(signal, :entities) || []
    type = facts["metric_type"] || "metric"
    window = facts["window"]
    server = single_server(entities)
    value = facts["value"]
    median = facts["median"]
    sigma = facts["sigma"]

    # B-3228: a host anomaly is not an orphan. Carry the projects already named
    # on the signal and everything the entity graph says runs on that server,
    # so a swap spike on a build host inherits its deployed projects as blast radius.
    declared =
      Enum.flat_map(entities, fn
        "project:" <> slug -> [slug]
        _ -> []
      end)

    hosted =
      if graph && server do
        graph |> EntityGraph.projects_on(server) |> MapSet.to_list()
      else
        []
      end

    projects = (declared ++ hosted) |> Enum.uniq() |> Enum.sort()

    message =
      "sustained #{type}#{if(window, do: " (#{window}m window)", else: "")} on #{server}: " <>
        "value #{value} vs baseline #{median} ± #{sigma}σ for #{facts["sustained_samples"]} sample(s)"

    %{
      id: to_string(get(signal, :source_ref)),
      ref: to_string(get(signal, :source_ref)),
      alert_type: "metric_anomaly",
      service_name: server,
      severity: "warning",
      category: "metrics",
      message: message,
      projects: projects,
      owner_projects: projects,
      entities: Enum.uniq(["rule:metric_anomaly" | entities]) ++ Enum.map(projects, &"project:#{&1}"),
      metadata: facts,
      first_failed_at: timestamp(get(signal, :observed_at)),
      status: "active",
      standalone: true,
      ack_reason: nil,
      acknowledged_until: nil
    }
  end

  @doc """
  B-2484: a `:security` signal as an observation. `signal` is an
  `Insight.Signal` (or a plain map with the same keys): kind `:security`,
  entities `server:<host>` + `<source>:<rule>` (+ `exepath:`), facts with the
  severity/message/source context, and — when correlate_job found one — a
  `benign_change` hint in metadata.

  A SINGLE security event is evidence, not a problem on its own: the
  observation is `standalone: false`, so only the SecurityBurst rule linking
  repeated hits forms a situation. The scorer reads severity as the security
  class for these (see Scorer).
  """
  def security_observation(signal) do
    facts = get(signal, :facts) || %{}
    entities = get(signal, :entities) || []
    severity = to_string(facts["severity"] || "info")
    rule = facts["rule"] || "unclassified"
    host = single_server(entities)
    meta = Map.merge(get(signal, :metadata) || %{}, facts)
    benign = Map.get(meta, "benign_change") == true

    # B-2746: edge signals ARE situations on their own (an IP scanning the
    # fleet); Falco/sshd singles are evidence until SecurityBurst links them.
    standalone = Map.get(meta, "standalone") == true

    # B-3226: edge scans carry `project:` entities (the backends they sprayed)
    # — surface them so blast_radius/importance score, and so the title names
    # the targets instead of the host the signal has no server entity for.
    projects =
      entities
      |> Enum.flat_map(fn
        "project:" <> slug -> [slug]
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.sort()

    target =
      cond do
        host != "unknown" and projects != [] -> " on #{host} (#{Enum.join(projects, ", ")})"
        host != "unknown" -> " on #{host}"
        projects != [] -> " targeting #{Enum.join(projects, ", ")}"
        true -> ""
      end

    %{
      id: to_string(get(signal, :source_ref)),
      ref: to_string(get(signal, :source_ref)),
      alert_type: "security",
      service_name: host,
      severity: severity,
      category: "security",
      message: "#{rule}#{target}: #{facts["message"] || ""}",
      projects: projects,
      owner_projects: [],
      entities: entities,
      metadata: Map.put(meta, "benign_change", benign),
      first_failed_at: timestamp(get(signal, :observed_at)),
      status: "active",
      standalone: standalone,
      ack_reason: nil,
      acknowledged_until: nil
    }
  end

  defp single_server(entities) do
    case for("server:" <> name <- entities, do: name) do
      [name | _] -> name
      _ -> "unknown"
    end
  end

  @doc """
  B-2491: a log finding as an observation. `finding` is a LogFinding (or a
  plain map with the same keys) plus `:project_slug`. The optional second
  argument is the `EntityGraph` (or a plain `%{ip => server_name}` map,
  fixtures/tests): the data-driven IP → server map its hosts resolve
  through, with `Topology` as the fallback (B-2500).

  Entities: the project, the servers its hosts run on, an `unknown:<host>`
  ref for every host that resolved to no server (counted as a replica, not
  dropped), the rule, and `error:<class>` when the finding is classified.
  Only a CRITICAL finding stands alone; a warning one appears only when a
  rule links it.
  """
  @spec log_finding_observation(map(), map() | nil) :: observation()
  def log_finding_observation(finding, graph \\ nil) do
    meta = get(finding, :metadata) || %{}
    slug = get(finding, :project_slug) || meta["service"]
    ip_servers = ip_server_map(graph)

    # B-2624: a finding that recorded no hosts (older rules, host syslog before
    # the hostname fix) still has the lines in its evidence.
    hosts =
      case meta["hosts"] do
        [_ | _] = hs ->
          hs

        _ ->
          finding
          |> get(:evidence)
          |> evidence_entries()
          |> OpsCenter.LogAnalysis.Rules.TransportErrorClass.distinct_hosts()
      end

    {resolved, unknown_hosts} =
      hosts
      |> Enum.map(fn host -> {host, server_of_host(host, ip_servers)} end)
      |> Enum.split_with(fn {_host, server} -> server != nil end)

    servers =
      resolved
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.sort()

    unknown_hosts =
      unknown_hosts
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.sort()

    class = meta["error_class"]
    id = to_string(get(finding, :id))
    severity = to_string(get(finding, :severity))

    entities =
      ["rule:#{get(finding, :rule_name)}"]
      |> Kernel.++(if slug, do: ["project:#{slug}"], else: [])
      |> Kernel.++(Enum.map(servers, &"server:#{&1}"))
      # B-2500: a host outside every known addressing scheme is recorded, so
      # the situation carries the replica the topology could not name.
      |> Kernel.++(Enum.map(unknown_hosts, &"unknown:#{&1}"))
      |> Kernel.++(if class, do: ["error:#{class}"], else: [])

    %{
      id: "lf-" <> id,
      ref: "log_findings:#{id}",
      alert_type: "log:#{get(finding, :rule_name)}",
      service_name: get(finding, :scope_key),
      severity: severity,
      category: finding |> get(:category) |> then(&((&1 && to_string(&1)) || "application")),
      message: get(finding, :message) || "",
      projects: if(slug, do: [slug], else: []),
      owner_projects: if(slug, do: [slug], else: []),
      entities: entities,
      metadata: meta,
      first_failed_at: timestamp(get(finding, :detected_at)),
      last_seen_at: timestamp(get(finding, :updated_at)),
      standalone: severity == "critical"
    }
  end

  defp evidence_entries(%{"entries" => entries}) when is_list(entries), do: entries
  defp evidence_entries(entries) when is_list(entries), do: Enum.filter(entries, &is_map/1)
  defp evidence_entries(_), do: []

  @doc """
  The server a log line came from, or nil. Resolution order (B-2500):

    1. the data-driven `ip → server` map — matches the bare address or the
       part after `@` (`<node>@10.10.<net>.x`, a future server10+'s bridge,
       anything the replica rows report);
    2. `Topology` as the fallback:
       * `<node>@172.20.N.x` / `172.20.N.x`: a VM on serverN's fc-bridge;
       * `10.80.N.x`: serverN's own WireGuard / mgmt address (B-2624);
       * `serverN`: host syslog's `hostname` (B-2624).

  `ip_servers` is the `EntityGraph`'s `server_of_ip` map (or the graph
  itself); `/1` resolves from `Topology` alone.
  """
  @spec server_of_host(String.t() | nil, %{optional(String.t()) => String.t()}) ::
          String.t() | nil
  def server_of_host(host), do: server_of_host(host, %{})

  def server_of_host(host, ip_servers) when is_binary(host) do
    if ip = host_ip(host) do
      Map.get(ip_server_map(ip_servers), ip) || by_topology(host)
    else
      by_topology(host)
    end
  end

  def server_of_host(_, _), do: nil

  defp by_topology(host) do
    cond do
      server = (ip = host_ip(host)) && OpsCenter.Topology.server_for_ip(ip) -> server
      OpsCenter.Topology.known?(host) -> host
      true -> nil
    end
  end

  # The dotted-quad address a host string names: the part after `@` when the
  # line carries a node name, else the string itself when it is a bare
  # address. A bare hostname is not an address.
  defp host_ip(host) do
    ip = host |> String.split("@") |> List.last()

    if Regex.match?(~r/^\d+\.\d+\.\d+\.\d+$/, ip || ""), do: ip
  end

  # The IP → server map, accepted as the EntityGraph itself (atom-keyed, has
  # `server_of_ip`) or as a plain map — fixtures and tests hand one in.
  defp ip_server_map(%{server_of_ip: m}) when is_map(m), do: m
  defp ip_server_map(m) when is_map(m), do: m
  defp ip_server_map(_), do: %{}

  @doc """
  Correlate observations into situations (pure). `changes` are recent
  `:change` signal rows (`%{id, entities, facts, observed_at}`); a change is
  never a member, only a node alerts can be grouped through and a root.
  """
  @spec correlate([observation()], map(), [map()]) :: [map()]
  def correlate(observations, graph, changes \\ []) do
    by_id = Map.new(observations, &{&1.id, &1})
    edges = Enum.flat_map(@rules, & &1.edges(observations, graph, changes))

    observations
    |> components(edges)
    |> Enum.map(fn ids ->
      {Enum.filter(ids, &Map.has_key?(by_id, &1)), edges_within(edges, ids)}
    end)
    |> Enum.reject(fn {members, _} -> members == [] end)
    # B-2491: a non-critical log finding is evidence, not a problem on its own —
    # it only forms a situation when a rule links it (e.g. shared_symptom).
    |> Enum.reject(fn {ids, evidence} ->
      evidence == [] and Enum.all?(ids, &(Map.get(by_id[&1], :standalone, true) == false))
    end)
    |> Enum.map(fn {ids, evidence} -> situation(Enum.map(ids, &by_id[&1]), evidence) end)
    |> Enum.sort_by(&{-&1.blast_radius, -length(&1.members), &1.key})
  end

  @doc "A situation's 'why grouped', one line per evidence edge."
  @spec why(map()) :: [String.t()]
  def why(%{evidence: []}), do: ["single alert — no rule linked it to another"]

  def why(%{evidence: evidence}) do
    evidence
    |> Enum.map(&(&1 |> edge() |> explain()))
    |> Enum.uniq()
  end

  # Evidence read back from the `situations` table has string keys; the
  # correlator's own output has atom keys. `why/1` takes both.
  defp edge(%{rule: _} = e), do: e
  defp edge(e) when is_map(e), do: %{rule: e["rule"], numbers: e["numbers"] || %{}}

  defp explain(%{rule: "same_advisory", numbers: %{"advisory" => adv}}), do: "same advisory #{adv}"

  defp explain(%{rule: "db_shared", numbers: %{"database" => db} = n}),
    do:
      "database #{db} problem#{if n["server"], do: " on #{n["server"]}"} precedes a symptom on " <>
        "#{n["project"]}, which uses it (lag #{n["lag_s"]}s)"

  defp explain(%{rule: "host_resource", numbers: %{"server" => s, "error_class" => c} = n}),
    do: "#{c} on #{s} within #{abs(n["lag_s"] || 0)}s of a #{s} data-path / capacity alert (same host)"

  defp explain(%{rule: "host_fanout", numbers: %{"server" => s} = n}),
    do: "host #{s} problem precedes a symptom on a project it hosts (lag #{n["lag_s"]}s)"

  defp explain(%{rule: "change_proximity", numbers: n}),
    do: "#{n["change"] || "change"} on #{n["entity"]} #{n["lag_s"]}s before (#{n["via"]})"

  defp explain(%{rule: "shared_symptom", numbers: %{"error_class" => c} = n}),
    do:
      "same error class `#{c}` on #{n["replicas"]} replica(s) of #{Enum.join(n["projects"] || [], ", ")}" <>
        if(n["all_replicas"], do: " — every replica", else: "")

  defp explain(%{rule: rule}), do: to_string(rule)

  defp situation(members, evidence) do
    projects = members |> Enum.flat_map(& &1.projects) |> Enum.uniq() |> Enum.sort()
    rules = evidence |> Enum.map(& &1.rule) |> Enum.uniq() |> Enum.sort()
    {rule, roots} = root(members, evidence)

    %{
      # Stable across ticks — "<rule>:<root entity refs>" — so the writer upserts
      # one row per problem instead of minting a new one every minute.
      key: "#{rule}:#{Enum.join(roots, ",")}",
      rule: rule,
      rules: if(rules == [], do: ["single"], else: rules),
      members: members |> Enum.map(& &1.ref) |> Enum.sort(),
      root_entities: roots,
      evidence: Enum.map(evidence, &%{&1 | from: node_ref(&1.from), to: node_ref(&1.to)}),
      entities: members |> Enum.flat_map(& &1.entities) |> Enum.uniq() |> Enum.sort(),
      projects: projects,
      blast_radius: length(projects),
      title: title(members, evidence, projects),
      first_seen_at:
        members
        |> Enum.map(& &1.first_failed_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.min(DateTime, fn -> nil end),
      correlator_version: @version
    }
  end

  # A synthetic node (`signals:<id>`, `symptom:<class>:<root>`) is already a
  # ref; a log-finding observation id is `lf-<id>`; an alert node is its bare id.
  defp node_ref("lf-" <> id), do: "log_findings:#{id}"

  defp node_ref(id) do
    if String.contains?(id, ":"), do: id, else: "alerts:#{id}"
  end

  # The situation's primary rule and its root entities: a host_fanout's servers
  # (the host is the root cause candidate), else the preceding changes, else the
  # shared advisories, else the single alert itself.
  defp root(members, evidence) do
    # B-2484: a security burst's root is the typed rule entity — the key is
    # stable across ticks AND hosts, so a 28-event storm is one situation and
    # the same rule recurring reopens it. Most specific first: a burst may
    # also carry change_proximity edges (was it us?).
    bursts =
      evidence
      |> Enum.filter(&(&1.rule == "security_burst"))
      |> Enum.map(& &1.numbers["rule"])
      |> Enum.uniq()
      |> Enum.sort()

    # B-2746: the recon→attack IP.
    source_crosses =
      evidence
      |> Enum.filter(&(&1.rule == "source_cross"))
      |> Enum.map(& &1.numbers["ip"])
      |> Enum.uniq()
      |> Enum.sort()

    # B-2768: the IP's edge rescans share the IP as root — stable key.
    edge_scans =
      evidence
      |> Enum.filter(&(&1.rule == "edge_scan_burst"))
      |> Enum.map(& &1.numbers["ip"])
      |> Enum.uniq()
      |> Enum.sort()

    changes =
      evidence
      |> Enum.filter(&(&1.rule == "change_proximity"))
      |> Enum.map(fn %{from: "signals:" <> id} -> "change:#{id}" end)
      |> Enum.uniq()
      |> Enum.sort()

    servers =
      evidence
      |> Enum.filter(&(&1.rule == "host_fanout"))
      |> Enum.map(&"server:#{&1.numbers["server"]}")
      |> Enum.uniq()
      |> Enum.sort()

    resource_hosts =
      evidence
      |> Enum.filter(&(&1.rule == "host_resource"))
      |> Enum.map(&"server:#{&1.numbers["server"]}")
      |> Enum.uniq()
      |> Enum.sort()

    # B-2494: a database root is more specific than its host: a wedged pool on
    # a build host is "example_app's database path", not "server6".
    databases =
      evidence
      |> Enum.filter(&(&1.rule == "db_shared"))
      |> Enum.map(&"database:#{&1.numbers["database"]}")
      |> Enum.uniq()
      |> Enum.sort()

    advisories =
      evidence
      |> Enum.filter(&(&1.rule == "same_advisory"))
      |> Enum.map(&"advisory:#{&1.numbers["advisory"]}")
      |> Enum.uniq()
      |> Enum.sort()

    symptom =
      evidence
      |> Enum.filter(&(&1.rule == "shared_symptom"))
      |> Enum.flat_map(&(&1.numbers["root"] || []))
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      bursts != [] -> {"security_burst", bursts}
      # B-2768: an IP's edge rescans share the IP as root — stable key.
      edge_scans != [] -> {"edge_scan_burst", edge_scans}
      # B-2746: one IP across edge + sshd + Falco — root at the IP.
      source_crosses != [] -> {"source_cross", source_crosses}
      databases != [] -> {"db_shared", databases}
      resource_hosts != [] -> {"host_resource", resource_hosts}
      servers != [] -> {"host_fanout", servers}
      changes != [] -> {"change_proximity", changes}
      symptom != [] -> {"shared_symptom", symptom}
      advisories != [] -> {"same_advisory", advisories}
      true -> {"single", members |> Enum.map(& &1.ref) |> Enum.sort()}
    end
  end

  defp title([one], [], _projects), do: String.slice(one.message, 0, 200)

  defp title(members, evidence, projects) do
    advisories =
      evidence
      |> Enum.filter(&(&1.rule == "same_advisory"))
      |> Enum.map(& &1.numbers["advisory"])
      |> Enum.uniq()

    servers =
      evidence
      |> Enum.filter(&(&1.rule == "host_fanout"))
      |> Enum.map(& &1.numbers["server"])
      |> Enum.uniq()

    changes =
      evidence
      |> Enum.filter(&(&1.rule == "change_proximity"))
      |> Enum.map(& &1.numbers["change"])
      |> Enum.uniq()

    symptoms =
      evidence
      |> Enum.filter(&(&1.rule == "shared_symptom"))
      |> Enum.map(& &1.numbers)
      |> Enum.uniq()

    databases =
      evidence
      |> Enum.filter(&(&1.rule == "db_shared"))
      |> Enum.map(& &1.numbers["database"])
      |> Enum.uniq()

    resource =
      evidence
      |> Enum.filter(&(&1.rule == "host_resource"))
      |> Enum.map(&{&1.numbers["server"], &1.numbers["error_class"]})
      |> Enum.uniq()

    cond do
      databases != [] ->
        "database #{Enum.join(databases, ", ")}: #{length(members) - 1} symptom(s) on #{Enum.join(projects, ", ")}"

      resource != [] ->
        Enum.map_join(resource, "; ", fn {s, cls} ->
          "#{s}: #{cls} alongside a data-path / capacity alert"
        end)

      servers != [] ->
        "#{Enum.join(servers, ", ")}: host problem with #{length(members) - 1} symptom alert(s) on #{Enum.join(projects, ", ")}"

      symptoms != [] ->
        Enum.map_join(symptoms, "; ", &symptom_title/1)

      changes != [] ->
        change_title(members, evidence, changes, projects)

      advisories != [] ->
        "#{Enum.join(advisories, ", ")} across #{length(projects)} project(s): #{Enum.join(projects, ", ")}"

      # B-3226: rules that link on shared entities rather than one of the
      # evidence shapes above (edge_scan_burst, SecurityBurst) still name what
      # they touch — "2 related alerts" with no target told the operator nothing.
      projects != [] ->
        "#{length(members)} related alert(s) on #{Enum.join(projects, ", ")}"

      true ->
        "#{length(members)} related alerts"
    end
  end

  defp symptom_title(%{"error_class" => c, "projects" => [p], "replicas" => r, "replicas_total" => t}),
    do: "#{p}: `#{c}` on #{r} of #{t} replica(s)"

  defp symptom_title(%{"error_class" => c, "projects" => ps}),
    do: "`#{c}` across #{length(ps)} projects: #{Enum.join(ps, ", ")}"

  # B-2486: the change edges know HOW each change is linked. When every link is
  # topology (host fan-out — the alert's projects arrived through the host), the
  # title names the host instead of inflating the project list:
  # "deploy on a compute host before a host alert". Otherwise the change part carries
  # what it was on and how it matched, then the usual member/project roll-up.
  defp change_title(members, evidence, kinds, projects) do
    edges = Enum.filter(evidence, &(&1.rule == "change_proximity"))
    host_edges = Enum.filter(edges, &server_entity?(&1.numbers["entity"]))

    if host_edges != [] and not Enum.any?(edges, &(&1.numbers["via"] == "direct")) do
      hosts =
        host_edges
        |> Enum.map(&bare_entity(&1.numbers["entity"]))
        |> Enum.uniq()
        |> Enum.join(", ")

      suffix =
        if length(members) == 1,
          do: "before a host alert",
          else: "before #{length(members)} alert(s) on #{hosts}"

      "#{Enum.join(Enum.reject(kinds, &is_nil/1), ", ")} on #{hosts} #{suffix}"
    else
      parts = edges |> Enum.map(&change_part/1) |> Enum.uniq()

      "#{Enum.join(parts, ", ")} shortly before #{length(members)} alert(s) on #{Enum.join(projects, ", ")}"
    end
  end

  defp change_part(%{numbers: n}), do: "#{n["change"] || "change"} on #{bare_entity(n["entity"])}#{via_note(n["via"])}"

  defp via_note("direct"), do: ""
  defp via_note(_), do: " (topology)"

  defp server_entity?("server:" <> _), do: true
  defp server_entity?(_), do: false

  defp bare_entity("server:" <> s), do: s
  defp bare_entity("project:" <> p), do: p
  defp bare_entity(other), do: other

  # Connected components (union-find over edge endpoints). Deterministic: each
  # component's ids sorted, components in order of their smallest id.
  defp components(observations, edges) do
    # Synthetic nodes (a change `signals:<id>`, a `symptom:<class>:<root>`) join
    # the union so observations group THROUGH them; `correlate/3` drops them
    # from the member list.
    change_nodes = for %{from: from} <- edges, String.contains?(from, ":"), do: {from, from}
    parents = Map.new(Enum.map(observations, &{&1.id, &1.id}) ++ change_nodes)

    parents =
      Enum.reduce(edges, parents, fn %{from: a, to: b}, acc ->
        if Map.has_key?(acc, a) and Map.has_key?(acc, b), do: union(acc, a, b), else: acc
      end)

    parents
    |> Map.keys()
    |> Enum.group_by(&find(parents, &1))
    |> Map.values()
    |> Enum.map(&Enum.sort/1)
    |> Enum.sort()
  end

  defp find(parents, x) do
    case parents[x] do
      ^x -> x
      p -> find(parents, p)
    end
  end

  defp union(parents, a, b) do
    {ra, rb} = {find(parents, a), find(parents, b)}
    if ra == rb, do: parents, else: Map.put(parents, max(ra, rb), min(ra, rb))
  end

  defp edges_within(edges, ids) do
    set = MapSet.new(ids)
    Enum.filter(edges, &(MapSet.member?(set, &1.from) and MapSet.member?(set, &1.to)))
  end

  defp get(map, key) when is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp timestamp(%DateTime{} = dt), do: dt
  defp timestamp(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp timestamp(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        dt

      _ ->
        case NaiveDateTime.from_iso8601(s) do
          {:ok, ndt} -> DateTime.from_naive!(ndt, "Etc/UTC")
          _ -> nil
        end
    end
  end

  defp timestamp(_), do: nil
end

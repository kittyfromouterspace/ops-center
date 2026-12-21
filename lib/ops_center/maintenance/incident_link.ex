defmodule OpsCenter.Maintenance.IncidentLink do
  @moduledoc """
  B-2556 (B-2498 part 2, owner option ii): the second reason a host unit may be
  restarted. `needrestart` owing it is the first; an open incident that names
  it is this one.

  An agent may propose restarting a unit `needrestart` does not owe (a wedged
  unit, not a library-superseded one: unbound during a guest-DNS outage)
  when the proposal links an open situation or alert. The dispatcher calls
  `check/3` at the moment of action, not at proposal time, so a link that has
  resolved or drifted since refuses as `incident_link_stale`.

  A link holds when ALL of these are true now:

    * it is still open: a situation `:open`, an alert `:active` or
      `:acknowledged`;
    * it is about this HOST: the situation has a `server:<host>` entity, or
      the alert's metadata or scope names the host;
    * it names this UNIT: the unit (with or without `.service`) appears as a
      `unit:` / `service:` entity, in the alert's `service` / `unit` / `units`
      metadata, as a segment of its scope, or through `@symptom_units`, the
      short explicit list of symptoms that point at one host unit (an
      `nxdomain` class means the host resolver).

  This module never approves anything. An incident restart is never
  auto-approved (`OpsCenter.Agent.UnitRestart.incident?/2`), the denylist
  still applies, and the dispatcher's advertised/lease/verify fences still run.
  """

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Insight.Situation

  # Symptom → the host units that symptom names. Explicit and short on purpose:
  # each entry is a claim that restarting that unit is a plausible fix for the
  # symptom, reviewed in code, not inferred.
  @symptom_units %{
    # Guests resolve through unbound on the bridge gateway (B-5119); a
    # host-side systemd-resolved fault can still produce the same symptom.
    "nxdomain" => ["unbound", "systemd-resolved"]
  }

  @open_alert [:active, :acknowledged]

  @type link :: %{optional(String.t()) => String.t()}

  @doc """
  What the approver of an incident restart needs to see: the linked
  situation's or alert's title, status, project(s) and ROOT entities, so they
  can tell a host-level fault (the resolver on that host) from a
  project-level one (every replica of one project, e.g. the 11-04 third_app DNS
  outage, which was a guest resolv.conf mode bug, B-2497, and which restarting
  systemd-resolved would not have fixed). nil for any other proposal. Never
  raises.
  """
  @spec context(String.t() | atom(), map() | nil) :: map() | nil
  def context(tool_name, %{} = args) do
    if OpsCenter.Agent.UnitRestart.incident?(tool_name, args) do
      case load(Map.new(args, fn {k, v} -> {to_string(k), v} end)) do
        {:ok, row} -> describe(row)
        {:error, reason} -> %{"link" => "unresolved", "reason" => inspect(reason)}
      end
    end
  rescue
    _ -> nil
  end

  def context(_tool_name, _args), do: nil

  @doc "Pure: the approval-card view of a loaded situation or alert."
  def describe({:situation, s}) do
    roots = s.root_entities || []

    %{
      "link" => "situation",
      "id" => s.id,
      "title" => s.title,
      "status" => to_string(s.status),
      "band" => s.band,
      "projects" => s.projects || [],
      "root_entities" => roots,
      "scope" => scope(roots)
    }
  end

  def describe({:alert, a}) do
    %{
      "link" => "alert",
      "id" => a.id,
      "title" => a.message,
      "status" => to_string(a.status),
      "alert_type" => to_string(a.alert_type),
      "service_name" => a.service_name,
      "root_entities" => [],
      "scope" =>
        if(Enum.any?(scope_segments(a.service_name), &String.starts_with?(&1, "server")),
          do: "host",
          else: "unknown"
        )
    }
  end

  # "host": the situation is rooted at a server; "project": rooted at a
  # project (every replica of one app; a host unit restart is unlikely to be
  # the fix); "fleet" or "unknown" otherwise.
  defp scope(roots) do
    cond do
      Enum.any?(roots, &String.starts_with?(&1, "server:")) -> "host"
      Enum.any?(roots, &String.starts_with?(&1, "project:")) -> "project"
      Enum.any?(roots, &(&1 == "fleet")) -> "fleet"
      true -> "unknown"
    end
  end

  @doc "The symptom → unit table (for docs and tests)."
  def symptom_units, do: @symptom_units

  @doc """
  Check the proposal's link against live rows. `link` carries `"situation_id"`
  or `"alert_id"`. Returns `:ok` or `{:error, reason}`; never raises.
  """
  @spec check(link() | nil, String.t(), String.t()) :: :ok | {:error, term()}
  def check(link, server, unit) do
    case load(link) do
      {:ok, row} -> verdict(row, server, unit)
      {:error, _} = e -> e
    end
  end

  defp load(%{"situation_id" => id}) when is_binary(id) and id != "" do
    case Ash.get(Situation, id, authorize?: false) do
      {:ok, s} -> {:ok, {:situation, s}}
      _ -> {:error, {:incident_link_stale, {:situation_not_found, id}}}
    end
  rescue
    _ -> {:error, {:incident_link_stale, {:situation_not_found, id}}}
  end

  defp load(%{"alert_id" => id}) when is_binary(id) and id != "" do
    case Ash.get(Alert, id, authorize?: false) do
      {:ok, a} -> {:ok, {:alert, a}}
      _ -> {:error, {:incident_link_stale, {:alert_not_found, id}}}
    end
  rescue
    _ -> {:error, {:incident_link_stale, {:alert_not_found, id}}}
  end

  defp load(_), do: {:error, :incident_link_missing}

  @doc "Whether a loaded situation or alert still justifies restarting `unit` on `server` (pure)."
  @spec verdict({:situation | :alert, map()}, String.t(), String.t()) :: :ok | {:error, term()}
  def verdict({kind, row}, server, unit) do
    base = base(unit)

    cond do
      not open?(kind, row) ->
        {:error, {:incident_link_stale, {kind, :closed, row.id}}}

      server not in hosts(kind, row) ->
        {:error, {:incident_link_stale, {kind, :other_host, row.id, server}}}

      base not in units(kind, row) ->
        {:error, {:incident_link_stale, {kind, :other_service, row.id, base}}}

      true ->
        :ok
    end
  end

  defp open?(:situation, s), do: s.status == :open
  defp open?(:alert, a), do: a.status in @open_alert

  defp hosts(:situation, s), do: refs(s.entities, "server")

  defp hosts(:alert, a) do
    meta = a.metadata || %{}
    [meta["server"], meta["host"], meta["server_name"] | scope_segments(a.service_name)]
  end

  defp units(:situation, s) do
    refs(s.entities, "unit") ++
      refs(s.entities, "service") ++
      Enum.flat_map(refs(s.entities, "error"), &Map.get(@symptom_units, &1, [])) ++
      Enum.flat_map(s.evidence || [], &meta_units/1)
  end

  defp units(:alert, a) do
    meta = a.metadata || %{}

    meta_units(meta) ++
      Enum.map(scope_segments(a.service_name), &base/1) ++
      Map.get(@symptom_units, meta["class"], [])
  end

  defp meta_units(meta) when is_map(meta) do
    [meta["service"], meta["unit"], meta["units"]]
    |> List.flatten()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&base/1)
  end

  defp meta_units(_), do: []

  defp refs(entities, type) do
    prefix = type <> ":"

    for e <- entities || [],
        is_binary(e),
        String.starts_with?(e, prefix),
        do: e |> String.replace_prefix(prefix, "") |> base()
  end

  defp scope_segments(name) when is_binary(name), do: String.split(name, "/", trim: true)
  defp scope_segments(_), do: []

  defp base(name), do: name |> String.trim() |> String.downcase() |> String.replace_suffix(".service", "")
end

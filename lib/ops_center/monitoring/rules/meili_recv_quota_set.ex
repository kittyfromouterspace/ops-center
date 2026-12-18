defmodule OpsCenter.Monitoring.Rules.MeiliRecvQuotaSet do
  @moduledoc """
  B-1646: a **quota on a Meili receive base** — configuration drift that wedges
  replication silently.

  The recv base (`*/meili_recvbase`) is where `zfs recv` lands every shipped
  snapshot. B-899 decided it carries NO quota ("a quota that is too tight wedges
  replication in a state that does not self-recover" — host_vars). The zfs role
  only manages `recordsize` there, so a hand-set quota is never reverted:
  a compute host's `quota=320G` (set 2026-07-02) wedged every incremental for 9 h on
  2026-09-29 (`destination … space quota exceeded`) while the pool had 210 GiB
  free and the transport's pool-level headroom guard saw nothing.

  Fires as soon as ANY quota appears, before it binds — the fix is one command.
  Reads the `datasets` fusebox posts in host facts (it reports `quota` for the
  recv base since B-833). Stale facts are skipped.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  @stale_threshold_seconds 300

  @impl true
  def remediation,
    do: %{
      owner: :gap,
      action: nil,
      note: "One `zfs set quota=none` on the host; no fenced agent primitive for zfs properties yet."
    }

  @impl true
  def runbook_path, do: "meili-auto-sync.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A Meili receive base carries a ZFS quota, against B-899 (the recv base must have none). " <>
      "Once the base plus an increment exceeds it, every `zfs recv` fails and the host serves a " <>
      "frozen corpus. Remove it on the host: `zfs set quota=none <dataset>` (PostgreSQL is " <>
      "protected by its own refreservation). Check `zpool history <pool> | grep quota` for who set it."
  end

  @impl true
  def evaluate do
    case safe_read() do
      {:ok, rows} ->
        rows
        |> Enum.filter(&fresh?/1)
        |> Enum.flat_map(&findings_for/1)

      _ ->
        []
    end
  end

  @doc "Pure: the findings for one host-facts row (or a map with `server_name` + `datasets`)."
  @spec findings_for(map()) :: [Finding.t()]
  def findings_for(%{server_name: server, datasets: datasets}) when is_list(datasets) do
    for ds <- datasets,
        name = get(ds, "name"),
        recv_base?(name),
        quota = get(ds, "quota_bytes"),
        is_integer(quota) and quota > 0 do
      avail = get(ds, "available_bytes")

      %Finding{
        rule_module: __MODULE__,
        scope_key: "#{server}/#{name}",
        severity: :warning,
        message:
          "#{server}: Meili receive base #{name} carries a ZFS quota of #{gib(quota)} GiB " <>
            "(#{gib(avail)} GiB left under it) — B-899 says none; a binding quota wedges " <>
            "replication. Fix: `zfs set quota=none #{name}`",
        metadata: %{
          "server" => server,
          "dataset" => name,
          "quota_bytes" => quota,
          "available_bytes" => avail
        }
      }
    end
  end

  def findings_for(_), do: []

  defp recv_base?(name) when is_binary(name), do: String.ends_with?(name, "/meili_recvbase")
  defp recv_base?(_), do: false

  # Host facts arrive string-keyed from JSON; tolerate atom keys too, without
  # ever minting an atom from stored data.
  defp get(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(map, fn {k, v} -> if is_atom(k) and Atom.to_string(k) == key, do: v end)
    end
  end

  defp get(_, _), do: nil

  defp gib(nil), do: "?"
  defp gib(bytes), do: Float.round(bytes / (1024 * 1024 * 1024), 1)

  defp fresh?(%{collected_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_threshold_seconds

  defp fresh?(_), do: false

  defp safe_read do
    Ash.read(HostFact, authorize?: false)
  rescue
    _ -> :error
  end
end

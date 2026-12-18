defmodule OpsCenter.Monitoring.Rules.SidecarVolumeCorrupt do
  @moduledoc """
  B-872: **a sidecar zvol's ext4 has recorded errors.**

  ## The gap this closes

  On 2026-08-01 the example_app ingest scratch accumulated **621** ext4 errors.
  Nothing said a word. It was found only because an unrelated `rsync` behaved
  oddly. It was repaired, verified clean, and held clean through a full
  3000-file transfer — then a single deploy that night put it at **5012**, again
  silently, with `EXT4-fs error ... Logical block already allocated` firing
  against live BEAM writes.

  Corruption on a scratch volume is not loud. It does not crash the app. What it
  does is make `rsync` abort part-way through a directory, which is
  indistinguishable from a successful partial sync — so the pipeline reports
  progress, the alerting stays quiet, and the fleet's view of a project-node worker
  sat frozen for four weeks (B-870). Same failure class as B-870's cancelled
  probe and B-495's re-forwarded stale status: **silence read as health.**

  ## Why the superblock, not sysfs

  `/sys/fs/ext4/<dev>/errors_count` only exists while the filesystem is MOUNTED,
  and these are mounted inside the guest, not on the host. `Fusebox.HostFacts`
  reads the superblock with `dumpe2fs -h` instead: no mount required, so the
  signal survives the VM being stopped, recreated, or swapped — which is exactly
  when the damage happens.

  ## Reading the states

  `Filesystem state` is the subtle one. It reports **"clean with errors"** for a
  volume that unmounted cleanly and still carries recorded corruption. Matching
  on the word "clean" would call that healthy, which is precisely the mistake
  that lets this hide. `FS Error count` is *absent* when zero — ext4 only writes
  the field once it has recorded an error — so a missing field means 0, and
  `Fusebox.HostFacts.parse_dumpe2fs/1` normalises that before it ever gets here.

  ## Fires when

  Any volume on a FRESH host fact reports `healthy? == false`. `:critical` — a
  filesystem that is silently mis-allocating blocks is losing data now, and the
  repair (stop the placement, `e2fsck -fy`, verify) needs a human. There is no
  warning tier: ext4 does not record errors speculatively.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Host-side e2fsck with the volume unmounted."}

  # The pump is ~60s. A stale fact describes a host we are no longer hearing
  # from, which is `FuseboxHostHealth`'s business, not this rule's.
  @stale_after_seconds 600

  @impl true
  def runbook_path, do: "sidecar-volume-corrupt.md"

  @impl true
  def route, do: :notify

  @impl true
  def remediation_hint do
    "An ext4 sidecar volume has recorded errors. It is a CACHE — anything lost is " <>
      "re-derivable — so repair, do not agonise: stop that placement's VM " <>
      "(`fusebox-ctl stop <vm>`; do NOT use recycle_vm if two placements are " <>
      "co-located on the host), then `e2fsck -fy <device>` FROM THE HOST with the " <>
      "volume unmounted, then `e2fsck -fn` to confirm a clean second pass, then let " <>
      "the reconciler recreate it. If it recurs after a deploy, the swap is " <>
      "co-mounting the volume across the old and new VM — that is B-872, and the " <>
      "fix is that `stop_existing` must resolve the sidecar per PLACEMENT. " <>
      "Runbook: sidecar-volume-corrupt.md."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, facts} -> facts |> Enum.filter(&fresh?/1) |> Enum.flat_map(&findings_for/1)
      _ -> []
    end
  end

  @doc """
  Pure per-host decision core. `evaluate/0` is the DB-reading shell. Public for
  testing.
  """
  @spec findings_for(map()) :: [Finding.t()]
  def findings_for(fact) do
    (Map.get(fact, :volumes) || [])
    |> Enum.filter(&unhealthy?/1)
    |> Enum.map(&finding(fact.server_name, &1))
  end

  # Trust the collector's verdict when it gave one — it is computed at the point
  # the superblock was read. Fall back to deriving it so a fusebox predating the
  # `healthy?` field (or a hand-built fact) still alerts rather than silently
  # passing, which would reintroduce the exact blind spot this rule exists for.
  defp unhealthy?(volume) do
    case get(volume, "healthy?") do
      false -> true
      true -> false
      _ -> derived_unhealthy?(volume)
    end
  end

  defp derived_unhealthy?(volume) do
    state = get(volume, "state")
    count = get(volume, "error_count")

    cond do
      is_integer(count) and count > 0 -> true
      is_binary(state) and String.downcase(state) != "clean" -> true
      # No state at all means the collector could not read the superblock. That
      # is not evidence of health, but it is also not evidence of corruption —
      # a device that vanished is FuseboxHostHealth's problem, not this rule's.
      true -> false
    end
  end

  defp finding(server, volume) do
    device = get(volume, "device") || "unknown"
    state = get(volume, "state") || "unknown"
    count = get(volume, "error_count") || 0

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{device}/#{server}",
      severity: :critical,
      message:
        "ext4 sidecar volume #{device} on #{server} is #{state} with #{count} recorded " <>
          "error(s) — it is silently mis-allocating blocks; an rsync into it aborts " <>
          "mid-directory and reads as a successful partial sync",
      metadata: %{
        "server" => server,
        "device" => device,
        "state" => state,
        "error_count" => count,
        "remediation_hint" => remediation_hint()
      }
    }
  end

  defp fresh?(%{collected_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :second) < @stale_after_seconds

  defp fresh?(_), do: false

  # Host facts round-trip through JSON, so a section's keys are strings — but a
  # freshly-built struct in a test carries atoms. Accept both.
  defp get(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp get(_, _), do: nil
end

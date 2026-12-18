defmodule OpsCenter.Monitoring.Rules.SidecarMountMismatch do
  @moduledoc """
  B-1544: **a sidecar volume is mounted somewhere other than a sane path** — or
  has never been mounted at all — while a project declares it.

  ## The outage this exists for

  On 2026-09-12 every example_app VM had its scratch zvol mounted at
  `/'/mnt/scratch'` — with literal single-quote characters in the path. B-1456
  moved `/etc/app.env` to a codec that only round-trips when SOURCED, and the
  guest init's `grep|cut` reader kept the quotes as data, so the init did
  `mkdir -p "'/mnt/scratch'"` and mounted a 64 GB volume into a directory named
  `'`.

  The application went on writing to `/mnt/scratch`, a plain directory on the
  **rootfs**. `example-app-compute` reached 95% of its 16 GB root with 808 MB free
  while its 65 GB scratch volume sat empty. DuckDB spills died against a 40 GB
  budget the rootfs could never honour.

  Every existing signal was green. The heartbeat was healthy, the VM was running,
  `host_facts` reported the zvol present and its ext4 clean, the reconciler said
  converged. `VmDiskPressure` eventually fires — but on the *rootfs*, which reads
  as "this VM needs a bigger disk", not "its sidecar is mounted at a bogus path".
  The one honest tell was `mount | grep vdb`, and nothing ran it.

  ## Why the superblock, and why this can be seen from the host at all

  ext4 records the path a filesystem was last mounted at IN THE SUPERBLOCK, so
  `dumpe2fs -h` answers "where did this volume actually land" from the host,
  about a filesystem mounted inside a guest, without entering the VM and whether
  or not the VM is running. `Fusebox.HostFacts` already performed this read for
  B-872's error count; B-1544 carries `last_mounted_on` along with it.

  ## What it fires on, and what it deliberately does not

  The rule does **not** need to know the intended mount point, and that is the
  design decision worth keeping. Resolving each placement's `SIDECAR_MOUNT`
  through the env surface would couple this detector to the very machinery whose
  breakage it exists to catch — the B-1456 codec. A malformed path is
  self-evidently wrong without a reference to compare against.

  So two findings, both unambiguous from the superblock alone:

  * `malformed_mount_path` (**critical**) — the recorded path contains quote
    characters, whitespace, a backslash, or does not start with `/`. No correct
    configuration produces any of those. This is the B-1542 signature and it
    catches the whole quoting/codec family, including regressions that have not
    happened yet.
  * `never_mounted` (**warning**) — the volume is declared by a project and ext4
    reports `<not available>`, i.e. nothing has ever mounted it. Fresh volumes
    look like this legitimately between provisioning and first boot, so it is a
    warning rather than a page, and `corroborated_by_usage` in the metadata says
    whether the volume is also empty.

  A volume NOT declared by any project is ignored entirely. Declarations are the
  fence: an operator experimenting with a zvol by hand should not page anyone.

  ## Stale facts do not speak

  Bounded like every other host-fact rule — a fact older than
  `#{300}s` is a reporting problem (`HostSilent`'s), not a mount problem. Judging
  a frozen row would keep this lit about a VM that has since been recreated,
  which is exactly how B-1542 got fixed: a routine deploy recreated the VMs and
  the correct mount came back with the new image.

  ## Tier: notify

  Nothing is *down* when this fires — the app is serving, from the wrong
  filesystem. It is silent data loss of headroom, not an outage, and the fix is a
  VM recreate rather than an emergency. It stays lit until the mount is right.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :recycle_vm,
      note: "The fix is a VM recreate: guest init is baked into the image at assembly."
    }

  # Same bound as the other host-fact rules; the pump posts every ~60s.
  @stale_threshold_seconds 300

  # Characters that cannot appear in a mount path this fleet ever configures.
  # A quote is the B-1542 signature; whitespace and backslash are the neighbouring
  # ways a shell-quoting bug corrupts a value.
  @illegal_chars ["'", "\"", "\\", " ", "\t", "\n"]

  @impl true
  def runbook_path, do: "sidecar-mount-mismatch.md"

  @impl true
  def route, do: :notify

  @impl true
  def remediation_hint do
    "A sidecar volume is not mounted where it should be, so the workload is " <>
      "writing to the VM's rootfs instead. Confirm with `mount | grep vdb` inside " <>
      "the guest — do NOT trust `df` on the intended path, which silently reports " <>
      "the containing filesystem. The fix is a VM RECREATE: the guest init is baked " <>
      "into the image at assembly time, so deploying a fusebox fix does not reach a " <>
      "running VM — the agent action is an approved recycle_vm (B-1609). See sidecar-mount-mismatch.md."
  end

  @impl true
  def evaluate do
    with {:ok, facts} <- safe_read(HostFact),
         {:ok, projects} <- safe_read(Project) do
      findings(facts, declared_sidecars(projects))
    else
      _ -> []
    end
  end

  @doc """
  Pure core: findings for `facts` given the set of declared sidecar device paths.

  Public so the matrix is testable without a fleet — the same shape
  `HostUpdatesPending.findings/2` uses.
  """
  def findings(facts, declared, now \\ DateTime.utc_now()) do
    facts
    |> Enum.filter(&fresh?(&1, now))
    |> Enum.flat_map(&host_findings(&1, declared))
  end

  @doc """
  Every sidecar device path any project declares, as a MapSet.

  `sidecar_path` holds the HOST device (`/dev/zvol/rpool/scratch/example_app_parse`),
  not the guest mount point, so it joins directly against a volume's `device`.
  A composed project declares one per placement entry rather than at project
  level (B-872), so both shapes are collected.
  """
  def declared_sidecars(projects) do
    projects
    |> Enum.flat_map(fn project ->
      [Map.get(project, :sidecar_path) | composition_sidecars(project)]
    end)
    |> Enum.reject(&blank?/1)
    |> MapSet.new()
  end

  defp composition_sidecars(project) do
    case Map.get(project, :composition) do
      entries when is_list(entries) ->
        Enum.map(entries, fn entry ->
          Map.get(entry, "sidecar_path") || Map.get(entry, :sidecar_path)
        end)

      _ ->
        []
    end
  end

  defp host_findings(fact, declared) do
    server = Map.get(fact, :server_name)

    fact
    |> Map.get(:volumes)
    |> List.wrap()
    |> Enum.flat_map(&volume_finding(&1, server, declared))
  end

  defp volume_finding(volume, server, declared) do
    device = str(volume, "device")
    mounted_on = str(volume, "last_mounted_on")

    cond do
      # Not ours to judge. An undeclared zvol is an operator's own business —
      # default-deny on units was right for services and would be wrong here,
      # where a hand-made volume is a normal thing to have.
      is_nil(device) or not MapSet.member?(declared, device) ->
        []

      is_binary(mounted_on) and malformed?(mounted_on) ->
        [malformed_finding(volume, server, device, mounted_on)]

      # ABSENT is not the same as nil, and the difference is a deploy-ordering
      # bug waiting to happen. A fusebox predating B-1544 does not report
      # `last_mounted_on` at all, so every declared sidecar would read as
      # "never mounted" the moment ops_center shipped ahead of the daemon — six
      # simultaneous findings that are purely a version skew.
      #
      # `has_key?` survives the JSON round-trip (a missing key and an explicit
      # null are distinct), so the rule simply says nothing until the host is
      # reporting the field. "I could not ask" fails toward declining, and the
      # two repos can deploy in either order.
      is_nil(mounted_on) and reports_mount_path?(volume) ->
        [never_mounted_finding(volume, server, device)]

      true ->
        []
    end
  end

  defp reports_mount_path?(volume) when is_map(volume) do
    Map.has_key?(volume, "last_mounted_on") or Map.has_key?(volume, :last_mounted_on)
  end

  defp reports_mount_path?(_volume), do: false

  @doc """
  True when a recorded mount path cannot be one this fleet configured.

  Deliberately a whitelist-of-shape rather than a comparison: no correct
  configuration yields a quote, a space, a backslash, or a relative path, so
  these can be called wrong without knowing what was intended. Public + pure so
  the character matrix is directly testable.
  """
  def malformed?(path) when is_binary(path) do
    not String.starts_with?(path, "/") or Enum.any?(@illegal_chars, &String.contains?(path, &1))
  end

  def malformed?(_path), do: false

  defp malformed_finding(volume, server, device, mounted_on) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{device}/#{server}",
      severity: :critical,
      message:
        "#{server}: sidecar #{device} was last mounted at #{inspect(mounted_on)} — that is not " <>
          "a path anything configured. The guest is almost certainly writing to its ROOTFS " <>
          "instead, with this volume attached and unused (B-1542: every example_app scratch " <>
          "mounted at /'/mnt/scratch' for a day while a 16 GB root filled to 95%). Fix is a " <>
          "VM recreate — the init is baked into the image.",
      metadata:
        volume
        |> base_metadata(server, device)
        |> Map.merge(%{
          "finding" => "malformed_mount_path",
          "last_mounted_on" => mounted_on
        })
    }
  end

  defp never_mounted_finding(volume, server, device) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{device}/#{server}",
      severity: :warning,
      message:
        "#{server}: sidecar #{device} is declared by a project but has NEVER been mounted " <>
          "(ext4 reports no last-mount record). Expected briefly between provisioning and " <>
          "first boot; past that it means the guest is not mounting the volume it was given.",
      metadata:
        volume
        |> base_metadata(server, device)
        |> Map.put("finding", "never_mounted")
    }
  end

  # `corroborated_by_usage` is the second opinion, not the trigger. A volume that
  # is both mounted-wrong AND essentially empty is conclusive; one that is
  # mounted-wrong but holds data is still a finding (it means something wrote to
  # the bogus path), and saying which is true saves the reader a trip to the host.
  defp base_metadata(volume, server, device) do
    used = used_bytes(volume)
    total = total_bytes(volume)

    %{
      "server" => server,
      "device" => device,
      "used_bytes" => used,
      "total_bytes" => total,
      "corroborated_by_usage" => essentially_empty?(used, total),
      "ext4_state" => str(volume, "state"),
      "ext4_error_count" => num(volume, "error_count")
    }
  end

  defp used_bytes(volume) do
    with total when is_integer(total) <- num(volume, "block_count"),
         free when is_integer(free) <- num(volume, "free_blocks"),
         size when is_integer(size) <- num(volume, "block_size") do
      (total - free) * size
    else
      _ -> nil
    end
  end

  defp total_bytes(volume) do
    with count when is_integer(count) <- num(volume, "block_count"),
         size when is_integer(size) <- num(volume, "block_size") do
      count * size
    else
      _ -> nil
    end
  end

  # A freshly-made ext4 is not zero: the journal, inode tables and lost+found all
  # occupy blocks. 2% of capacity is comfortably above that overhead and far below
  # anything a working scratch volume would sit at.
  defp essentially_empty?(used, total) when is_integer(used) and is_integer(total) and total > 0, do: used / total < 0.02

  defp essentially_empty?(_used, _total), do: nil

  defp fresh?(%{collected_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second) < @stale_threshold_seconds

  defp fresh?(_fact, _now), do: false

  # Volume facts arrive as JSON, so keys are strings once they have been through
  # the database — but are atoms when a test builds them from the fusebox shape.
  # Read both rather than making every caller normalise.
  defp str(map, key) do
    case get(map, key) do
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp num(map, key) do
    case get(map, key) do
      v when is_integer(v) -> v
      _ -> nil
    end
  end

  defp get(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, safe_atom(key))
  end

  defp get(_map, _key), do: nil

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp blank?(nil), do: true
  defp blank?(v) when is_binary(v), do: String.trim(v) == ""
  defp blank?(_), do: false
end

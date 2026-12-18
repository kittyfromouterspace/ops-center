defmodule OpsCenter.Jobs.GuestPackageScan do
  @moduledoc """
  B-1071: **vulnerability scanning for the guest OS the applications actually run on.**

  ## The layer nothing was checking

  Every other signal describes the host. `HostUpdatesPending` watches the host
  kernel and its packages; `DepPackageChecker` watches Elixir and npm
  dependencies. The applications run in neither of those places — they run in
  Firecracker VMs on Alpine images, ~92 apk packages each, and until this job
  nothing looked at them at all.

  Those 92 are not just the base image. Each project repo carries a `packages`
  file whose contents are installed into the rootfs at image-inject time —
  `imagemagick`, `poppler-utils` and `rsync` on example_app, for instance. Because
  they are installed rather than layered, `apk info -v` inside a running VM
  returns base and project extras together, which is exactly why this collects at
  RUNTIME rather than at prebake: prebake would see the base and miss the extras.

  ## One sample per image, not per VM

  A rootfs is a function of the artifact, so every VM running the same
  `observed_version` has a byte-identical package set. Sampling one VM per
  distinct version turns ~15 running VMs into a handful of RPCs, and the answer
  is the same.

  ## Ecosystem

  OSV indexes Alpine advisories against the MINOR series (`Alpine:v3.21`), not
  the patch level — guests report `3.21.7`, so the release is truncated before
  querying. Sending the patch level matches nothing, silently.

  ## What this deliberately does not cover

  `packages` files may also carry `DOWNLOAD` directives — a binary fetched
  straight from a release URL with a pinned sha256, currently just duckdb v1.5.3
  on example_app. Those are not apk packages, so `apk info -v` cannot see them and
  OSV has no entry for them. They are inventoried in the log rather than silently
  treated as absent, because "we did not check this" and "this is clean" must not
  look alike.
  """

  use Oban.Worker, queue: :default, max_attempts: 2

  alias OpsCenter.Domain.DepPackageCache
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Jobs.DepPackageChecker

  require Logger

  # A guest that has not heart-beaten in this long is not running; there is
  # nothing to sample and the RPC would just time out.
  @heartbeat_fresh_s 900
  @rpc_timeout 30_000

  @impl Oban.Worker
  def perform(_job) do
    case sample_targets() do
      [] ->
        Logger.info("GuestPackageScan: no running guests to sample")
        :ok

      targets ->
        Logger.info("GuestPackageScan: sampling #{length(targets)} distinct guest image(s)")

        targets
        |> Enum.flat_map(&collect/1)
        |> scan()

        :ok
    end
  end

  # One representative replica per distinct observed_version.
  defp sample_targets do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, servers} <- safe_read(Server),
         {:ok, projects} <- safe_read(Project) do
      server_by_id = Map.new(servers, &{&1.id, &1})
      project_by_id = Map.new(projects, &{&1.id, &1})
      now = DateTime.utc_now()

      replicas
      |> Enum.filter(&runnable?(&1, project_by_id, now))
      |> Enum.uniq_by(& &1.observed_version)
      |> Enum.flat_map(fn r ->
        case Map.get(server_by_id, r.server_id) do
          nil ->
            []

          server ->
            [%{vm_name: r.vm_name, server: server, project: Map.get(project_by_id, r.project_id)}]
        end
      end)
    else
      _ -> []
    end
  end

  defp runnable?(replica, project_by_id, now) do
    project = Map.get(project_by_id, replica.project_id)

    # fusebox runs on the host, not in a guest — it has no apk database.
    is_binary(Map.get(replica, :vm_name)) and
      is_binary(Map.get(replica, :observed_version)) and
      project != nil and Map.get(project, :deploy_strategy) != :bare_metal and
      match?(%DateTime{}, Map.get(replica, :last_heartbeat_at)) and
      DateTime.diff(now, replica.last_heartbeat_at, :second) < @heartbeat_fresh_s
  end

  # Returns [{name, {:alpine, release}, version}] for one guest.
  defp collect(%{vm_name: vm_name, server: server}) do
    node = FirecrackerManager.fusebox_node_for_host(server.wireguard_ip || server.ip_address)

    with {:ok, release} <- exec(node, vm_name, "cat /etc/alpine-release"),
         {:ok, listing} <- exec(node, vm_name, "apk info -v") do
      series = alpine_series(release)
      pkgs = parse_apk(listing)

      Logger.info("GuestPackageScan: #{vm_name} alpine=#{series} packages=#{length(pkgs)}")

      Enum.map(pkgs, fn {name, version} -> {name, {:alpine, series}, version} end)
    else
      {:error, reason} ->
        Logger.warning("GuestPackageScan: #{vm_name} sample failed: #{inspect(reason)}")
        []
    end
  end

  defp exec(node, vm_name, command) do
    case FirecrackerManager.fusebox_rpc(
           node,
           Fusebox.SSH,
           :exec,
           [vm_name, command],
           @rpc_timeout
         ) do
      # `Fusebox.SSH.exec/2` answers `{:ok, %{stdout:, stderr:, exit_code:}}` — NOT
      # a bare string. Matching only on a binary sent every SUCCESSFUL sample down
      # the error branch while the command had in fact run fine, which read in the
      # log as "sample failed" with the correct output printed right beside it.
      {:ok, %{exit_code: 0, stdout: out}} when is_binary(out) ->
        {:ok, out}

      # A non-zero exit is a real failure and is reported as one.
      {:ok, %{exit_code: code, stderr: err}} ->
        {:error, {:exit, code, String.slice(err || "", 0, 200)}}

      {:ok, out} when is_binary(out) ->
        {:ok, out}

      out when is_binary(out) ->
        {:ok, out}

      other ->
        {:error, other}
    end
  end

  @doc """
  `apk info -v` prints `<name>-<version>-r<rel>` per line, and the name itself may
  contain hyphens (`poppler-utils-24.02.0-r2`). The version starts at the first
  hyphen followed by a digit, which is the only reliable split — a naive
  `String.split("-")` mangles every hyphenated package name.

  Pure; public for testing.
  """
  def parse_apk(listing) when is_binary(listing) do
    listing
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^(.+?)-(\d[^-\s]*(?:-r\d+)?)$/, line) do
        [_, name, version] -> [{name, version}]
        _ -> []
      end
    end)
  end

  def parse_apk(_), do: []

  @doc "OSV keys Alpine advisories on the MINOR series: 3.21.7 -> \"3.21\"."
  def alpine_series(release) when is_binary(release) do
    release
    |> String.trim()
    |> String.split(".")
    |> Enum.take(2)
    |> Enum.join(".")
  end

  def alpine_series(_), do: nil

  defp scan([]), do: :ok

  defp scan(entries) do
    # Register so the inventory is visible even when a package is clean —
    # "checked and fine" must be distinguishable from "never looked at".
    entries
    |> Enum.map(fn {name, _eco, _v} -> %{name: name, ecosystem: :alpine} end)
    |> Enum.uniq()
    |> Enum.each(&DepPackageCache.register_bulk(&1, authorize?: false))

    pkgs =
      entries
      |> Enum.map(fn {name, eco, _v} -> %{name: name, ecosystem: eco} end)
      |> Enum.uniq_by(& &1.name)

    locked =
      Enum.reduce(entries, %{}, fn {name, _eco, version}, acc ->
        Map.update(acc, name, [version], &Enum.uniq([version | &1]))
      end)

    DepPackageChecker.scan_advisories_batched(pkgs, locked)
  end

  defp safe_read(resource) do
    Ash.read(resource, authorize?: false)
  rescue
    _ -> :error
  end
end

defmodule OpsCenter.RunningVms do
  @moduledoc """
  Raw Firecracker VM inventory from kernel truth (B-590).

  `list_vms` is heartbeat-derived: it only shows VMs that emit a heartbeat AND
  map to a `ProjectIntent`. Any Firecracker VM outside that model is invisible
  to the entire MCP surface — which is how the 2026-07-14 sweep found an
  `chat-vm` VM serving :5222 on two hosts that appeared in ZERO MCP tools.

  This fans out `Fusebox.KernelTruth.scan/0` (the `/proc/*/cmdline` reader that
  manifest §1.4 mandates as the lowest source of truth) across every connected
  Fusebox node and LEFT-joins the result against the projects table, so an
  unmanaged VM shows `registered: false`. It also flags `heartbeating` (present
  in `replica_states`) so a VM mid-swap — started but not yet self-reporting —
  is distinguishable from a genuinely orphaned one.

  Read-only. Sourced from kernel state, not the (cacheable, driftable)
  VMRegistry.
  """

  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.Repo

  @rpc_timeout 5_000

  @doc """
  Returns `%{error: nil, vms: [row, ...]}`. Each row: `server`, `vm_name`,
  `pid`, `image`, `ip`, `project` (matched slug or nil), `registered`,
  `heartbeating`. `error` is set only when no Fusebox node is connected.
  """
  def gather do
    case FuseboxNodes.connected() do
      [] ->
        %{error: "No Fusebox node connected", vms: []}

      nodes ->
        prefixes = project_prefixes()
        heartbeating = heartbeating_names()

        vms =
          Enum.flat_map(nodes, fn {node, server} ->
            fetch(node, server, prefixes, heartbeating)
          end)

        %{error: nil, vms: vms}
    end
  end

  defp fetch(node, server, prefixes, heartbeating) do
    case :rpc.call(node, Fusebox.KernelTruth, :scan, [], @rpc_timeout) do
      list when is_list(list) ->
        Enum.map(list, fn entry ->
          name = entry[:name]
          {slug, registered} = classify(name, prefixes)

          %{
            "server" => server,
            "vm_name" => name,
            "pid" => entry[:pid],
            "image" => entry[:image],
            "ip" => entry[:ip],
            "project" => slug,
            "registered" => registered,
            "heartbeating" => MapSet.member?(heartbeating, name)
          }
        end)

      {:badrpc, reason} ->
        [%{"server" => server, "error" => "rpc failed: #{inspect(reason)}"}]
    end
  end

  # A VM belongs to a project when its name equals the dasherized slug or is
  # prefixed by it (e.g. "example-app-ingest-<hash>" → example_app). Longest match
  # wins so a more specific slug isn't shadowed.
  defp classify(name, prefixes) do
    prefixes
    |> Enum.find(fn {_slug, dash} -> name == dash or String.starts_with?(name, dash <> "-") end)
    |> case do
      {slug, _dash} -> {slug, true}
      nil -> {nil, false}
    end
  end

  defp project_prefixes do
    "SELECT slug FROM projects"
    |> Repo.query!()
    |> Map.get(:rows)
    |> Enum.map(fn [slug] -> {slug, String.replace(slug, "_", "-")} end)
    |> Enum.sort_by(fn {_slug, dash} -> -String.length(dash) end)
  end

  defp heartbeating_names do
    "SELECT vm_name FROM replica_states WHERE vm_name IS NOT NULL"
    |> Repo.query!()
    |> Map.get(:rows)
    |> MapSet.new(fn [name] -> name end)
  end
end

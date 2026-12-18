defmodule OpsCenter.Jobs.CloudflareRangesRefresh do
  @moduledoc """
  B-2203: keep every HAProxy's Cloudflare edge list equal to what Cloudflare
  publishes. Runs every 6 h.

  `OpsCenter.Edge.CloudflareRanges` validates the published list and decides.
  This module applies the decision to each connected Fusebox host whose HAProxy
  has the list loaded, over the two primitives ops_center already uses there:

    1. The runtime API (`Fusebox.HAProxyRuntime.exec/1`): `prepare acl`, an
       `add acl @<version>` per range, then `commit acl @<version>`. The commit
       swaps the whole in-memory list atomically, and a failed `add` means no
       commit, so a half-built list is never live.
    2. `Fusebox.FS.write_file/2`. The file is what HAProxy loads on its next
       reload or restart.

  ## Why not just rewrite the file and reload

  `Fusebox.HAProxy.assemble_and_reload/0` reloads only when the assembled config
  TEXT changes (B-617), and a `-f` list file is not part of that text. A
  rewritten list alone would sit unread until some unrelated change forced a
  reload, and forcing one is exactly what B-617 found can take an edge down.
  The runtime swap needs no reload at all.

  ## The order is memory, then file

  HAProxy validates every entry as it is added, and a rejected one stops the
  run before the commit. Only a list HAProxy accepted and committed, and that
  reads back equal, is written to the file. The other order was tried and is
  wrong: against a real HAProxy 3.2 an entry it rejected was already in the
  file, and HAProxy refuses a config whose `-f` file holds a bad entry, so the
  next reload would fail `haproxy -c` and freeze Fusebox's assembler (B-068).

  If the file write fails after a good swap, the host enforces the new list and
  its file still holds the old, valid one. A reload in between reverts to the
  old list, which is safe, and the next run (6 h) rewrites the file.

  ## What it reports

  One event rule, `CloudflareRangesRefresh`, which notifies:

    * every applied change, per host, with what was added and removed;
    * every refusal and every failure. These re-fire on every run, so the alert
      stays open until a run succeeds and then ages out (13 h TTL).
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Edge.CloudflareRanges
  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.CloudflareRangesRefresh, as: Rule

  require Logger

  @rpc_timeout 10_000
  @fetch_timeout 15_000

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 5)

  @impl Oban.Worker
  def perform(_job) do
    findings =
      case fetch() do
        {:ok, published} -> refresh_fleet(FuseboxNodes.connected(), published, &rpc/4)
        {:error, reason} -> [upstream_finding(reason)]
      end

    if findings != [], do: AlertManager.submit_findings(findings)
    :ok
  end

  @doc """
  Refresh every node and return the findings to raise. Public so a test can
  drive it with a fake `rpc` (`fn node, module, fun, args -> result end`).
  """
  @spec refresh_fleet([{node(), String.t()}], [String.t()], function()) :: [Finding.t()]
  def refresh_fleet(nodes, published, rpc) do
    results =
      Enum.map(nodes, fn {node, server} -> {server, refresh_host(node, published, rpc)} end)

    Enum.each(results, fn {server, result} ->
      Logger.info("CloudflareRangesRefresh: #{server} #{inspect(result)}")
    end)

    in_scope = Enum.reject(results, fn {_server, result} -> result == :not_in_scope end)

    coverage =
      if nodes != [] and in_scope == [] do
        [coverage_finding(Enum.map(nodes, &elem(&1, 1)))]
      else
        []
      end

    Enum.flat_map(in_scope, fn {server, result} -> host_findings(server, result) end) ++ coverage
  end

  @doc """
  Bring one host to `published`. Returns:

    * `:not_in_scope` when its HAProxy does not have the list loaded;
    * `{:current, path}` when file and memory already match;
    * `{:applied, path, %{added: _, removed: _, file_only?: _}}`;
    * `{:refused, path, reason}` when the guard refuses the change;
    * `{:failed, step, reason}` when a step on the host failed.
  """
  @spec refresh_host(node(), [String.t()], function()) :: term()
  def refresh_host(node, published, rpc) do
    with {:ok, acls} <- runtime(rpc, node, "show acl"),
         path when is_binary(path) <- CloudflareRanges.loaded_path(acls) || :not_in_scope,
         {:ok, live} <- live_entries(rpc, node, path),
         {:ok, file} <- file_entries(rpc, node, path) do
      bring_current(rpc, node, path, live, file, published)
    else
      :not_in_scope ->
        :not_in_scope

      # No runtime socket file at all: this host runs no serving HAProxy (the
      # build hosts' proxy has none), so there is no list here to keep. Seen on
      # several hosts at the first run. A serving host whose HAProxy is down
      # is `HAProxyDown`'s finding, not this job's.
      {:failed, {:runtime, "show acl"}, {:error, {:socket_connect_failed, :enoent}}} ->
        :not_in_scope

      {:failed, _step, _reason} = failed ->
        failed
    end
  end

  defp bring_current(rpc, node, path, live, file, published) do
    case CloudflareRanges.decide(live, published) do
      {:refuse, reason} ->
        {:refused, path, reason}

      :unchanged ->
        if CloudflareRanges.same?(file, published) do
          {:current, path}
        else
          # Memory is right, the file is not: the next reload would revert it.
          with :ok <- write_file(rpc, node, path, published) do
            {:applied, path, %{added: [], removed: [], file_only?: true}}
          end
        end

      {:apply, change} ->
        with :ok <- swap(rpc, node, path, published),
             :ok <- verify(rpc, node, path, published),
             :ok <- write_file(rpc, node, path, published) do
          {:applied, path, Map.put(change, :file_only?, false)}
        end
    end
  end

  # ── host steps ────────────────────────────────────────────────────────────

  defp live_entries(rpc, node, path) do
    with {:ok, out} <- runtime(rpc, node, "show acl #{path}") do
      case CloudflareRanges.parse_show_acl_entries(out) do
        {:ok, entries} -> {:ok, entries}
        {:error, reason} -> {:failed, :read_live, reason}
      end
    end
  end

  defp file_entries(rpc, node, path) do
    case call(rpc, node, Fusebox.FS, :read_file, [path]) do
      {:ok, content} when is_binary(content) ->
        case CloudflareRanges.parse_list_file(content) do
          {:ok, entries} -> {:ok, entries}
          {:error, reason} -> {:failed, :read_file, reason}
        end

      # A missing file is a reload waiting to fail; writing it is the fix.
      {:error, :enoent} ->
        {:ok, []}

      other ->
        {:failed, :read_file, other}
    end
  end

  defp write_file(rpc, node, path, published) do
    case call(rpc, node, Fusebox.FS, :write_file, [path, CloudflareRanges.render(published)]) do
      :ok -> :ok
      other -> {:failed, :write_file, other}
    end
  end

  defp swap(rpc, node, path, published) do
    with {:ok, out} <- runtime(rpc, node, "prepare acl #{path}"),
         {:ok, version} <- prepared_version(out),
         :ok <- add_all(rpc, node, path, version, published) do
      case runtime(rpc, node, "commit acl @#{version} #{path}") do
        {:ok, out} -> if blank?(out), do: :ok, else: {:failed, :commit, String.trim(out)}
        failed -> failed
      end
    end
  end

  defp prepared_version(out) do
    case Regex.run(~r/New version created: (\d+)/, out) do
      [_, version] -> {:ok, version}
      _ -> {:failed, :prepare, String.trim(out)}
    end
  end

  # Any output from `add acl` is an error message (success prints nothing). The
  # first one stops the run before the commit, so the prepared version is
  # abandoned and the live list is untouched.
  defp add_all(rpc, node, path, version, published) do
    Enum.reduce_while(published, :ok, fn cidr, :ok ->
      case runtime(rpc, node, "add acl @#{version} #{path} #{cidr}") do
        {:ok, out} ->
          if blank?(out),
            do: {:cont, :ok},
            else: {:halt, {:failed, :add, {cidr, String.trim(out)}}}

        failed ->
          {:halt, failed}
      end
    end)
  end

  # The runtime API answers a successful `add`/`commit` with nothing but the
  # terminating newline(s).
  defp blank?(out), do: String.trim(out) == ""

  defp verify(rpc, node, path, published) do
    with {:ok, live} <- live_entries(rpc, node, path) do
      if CloudflareRanges.same?(live, published),
        do: :ok,
        else: {:failed, :verify, %{live: live}}
    end
  end

  defp runtime(rpc, node, command) do
    case call(rpc, node, Fusebox.HAProxyRuntime, :exec, [command]) do
      {:ok, out} when is_binary(out) -> {:ok, out}
      other -> {:failed, {:runtime, command}, other}
    end
  end

  defp call(rpc, node, module, fun, args) do
    rpc.(node, module, fun, args)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp rpc(node, module, fun, args), do: :rpc.call(node, module, fun, args, @rpc_timeout)

  # ── upstream ──────────────────────────────────────────────────────────────

  defp fetch do
    case Req.get(CloudflareRanges.api_url(), receive_timeout: @fetch_timeout, retry: :transient) do
      {:ok, %Req.Response{status: 200, body: body}} -> CloudflareRanges.from_api(body)
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, {:fetch_failed, reason}}
    end
  end

  # ── findings ──────────────────────────────────────────────────────────────

  @doc false
  # Public for tests: which results notify, and how loudly.
  @spec host_findings(String.t(), term()) :: [Finding.t()]
  def host_findings(_server, {:current, _path}), do: []

  def host_findings(server, {:applied, path, change}) do
    [
      finding(server, :info, applied_message(server, change), %{
        "outcome" => "applied",
        "path" => path,
        "added" => change.added,
        "removed" => change.removed,
        "file_only" => change.file_only?
      })
    ]
  end

  def host_findings(server, {:refused, path, {:too_many_removed, removed, allowance}}) do
    [
      finding(
        server,
        :warning,
        "Cloudflare's published list would remove #{length(removed)} range(s) from #{server}, " <>
          "more than the #{allowance} one run may remove. Nothing was changed: confirm on " <>
          "cloudflare.com/ips, then apply by hand (runbook).",
        %{"outcome" => "refused", "path" => path, "removed" => removed, "allowance" => allowance}
      )
    ]
  end

  def host_findings(server, {:failed, step, reason}) do
    [
      finding(
        server,
        :warning,
        "Could not update the Cloudflare edge list on #{server} (step #{inspect(step)}): " <>
          "#{inspect(reason, limit: 20)}",
        %{"outcome" => "failed", "step" => inspect(step), "reason" => inspect(reason, limit: 50)}
      )
    ]
  end

  defp applied_message(server, %{file_only?: true}) do
    "Rewrote the Cloudflare edge list file on #{server}; the live list was already current."
  end

  defp applied_message(server, %{added: added, removed: removed}) do
    "Updated the Cloudflare edge list on #{server}: added #{fmt(added)}, removed #{fmt(removed)}."
  end

  defp fmt([]), do: "none"
  defp fmt(cidrs), do: Enum.join(cidrs, ", ")

  defp upstream_finding(reason) do
    %Finding{
      rule_module: Rule,
      scope_key: "cloudflare_ranges/upstream",
      severity: :warning,
      message:
        "Cloudflare's published edge list was not applied: #{inspect(reason, limit: 20)}. " <>
          "The hosts keep the list they have.",
      metadata: %{"outcome" => "upstream_refused", "reason" => inspect(reason, limit: 50)}
    }
  end

  defp coverage_finding(servers) do
    %Finding{
      rule_module: Rule,
      scope_key: "cloudflare_ranges/coverage",
      severity: :warning,
      message:
        "No connected HAProxy has the Cloudflare edge list loaded (checked #{Enum.join(servers, ", ")}). " <>
          "Either B-2176 is not deployed or the list file was renamed.",
      metadata: %{"outcome" => "no_host_in_scope", "servers" => servers}
    }
  end

  defp finding(server, severity, message, metadata) do
    %Finding{
      rule_module: Rule,
      scope_key: "cloudflare_ranges/#{server}",
      severity: severity,
      message: message,
      metadata: Map.put(metadata, "server", server)
    }
  end
end

defmodule OpsCenter.Monitoring.Rules.ManagedServiceDown do
  @moduledoc """
  B-823: **a declared `ManagedService` is not live.**

  ## The gap this closes

  One rule for every non-Project thing, instead of a bespoke rule per thing
  written after each outage. This single rule is what would have caught, without
  any of them needing their own code:

    * **chat-vm down on both nodes for ~25h** (B-818) — `running_vms` could see
      it was gone; nothing compared that against a declaration, because none
      existed
    * **a build host's haproxy `failed` for a week** (B-698) — which produced a
      hardcoded six-entry watch-list instead of a model
    * **any future pinned VM or host unit**, on the day it is declared rather
      than the day it breaks

  ## Detection

  Per **(service, host)**, so a two-node service reports each node separately and
  losing one node is visible before losing both. Only `enabled` rows count, so a
  service can be parked without deleting the row (deleting loses the recovery
  note and the fact we ever knew about it).

  Observation is delegated to whoever already sees the thing — this rule adds no
  new plumbing:

  | kind | judged by |
  |---|---|
  | `:host_unit` | `HostFact.services.units[name] == "active"` (B-434/B-698 feed) |
  | `:pinned_vm` | the VM name present in kernel truth (`RunningVms`, B-590) |

  `:timer`, `:data_service` and `:external` are declarable now and deliberately
  **not** evaluated yet — their observation lands with B-828 and the Tier-2 work.
  A rule that silently reported "live" for a kind it cannot actually see would be
  worse than one that says nothing, so they are skipped explicitly rather than
  defaulting to healthy.

  ## Two ways this refuses to cry wolf

  **Stale facts are skipped, not failed.** A `HostFact` row older than the pump's
  cadence means the host stopped reporting — that is `FuseboxHostHealth` /
  host-facts-stale territory, not evidence the unit died. Judging on a frozen row
  is the B-147 lesson.

  **Kernel-truth failure fails OPEN.** `RunningVms.gather/0` RPCs every fusebox
  node; an RPC blip must never manufacture a fleet-wide "everything is down".
  When the scan errors we skip `:pinned_vm` rows entirely for that tick.

  ## Planned Meili downtime is info, not an outage

  `meilisearch.service` stops on purpose: every activation roll restarts it onto a
  new clone, and a re-seed keeps it down for the hours a full send takes
  (2026-10-12: three hours of a CRITICAL "not live on server5" re-notified while
  everyone knew why). In both cases the controller (or the operator) first gates
  the host's `meili-local` into HAProxy maintenance, and search is served by the
  peer. So a Meili finding on a host in `MeiliReplication.gated_out_hosts/0` is
  rewritten to an `:info` "out of rotation on purpose" finding
  (`soften_gated_meili/2`). A gated host whose state cannot be read stays loud.
  Staleness of a host that stays gated too long is `MeiliActivationLag`'s job.

  ## Tier

  Severity follows the row's `criticality`, so the declaration decides how loud
  its own absence is. Routes `:notify`: by the time this fires the thing is
  already gone, and the value is being loud early rather than at 3am.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :converger, action: nil, note: "Convergers.ManagedUnit restarts a declared host unit."}

  # The fusebox pump posts every ~60s; ControlPlaneUnitFailed uses the same
  # bound. A row older than this is a reporting problem, not a unit problem.
  @stale_threshold_seconds 300

  @evaluated_kinds [:host_unit, :pinned_vm]

  @impl true
  def runbook_path, do: "managed-service-down.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # Shadow while the registry is seeded (B-825). A registry that is wrong on day
  # one — a name that does not match the real unit, a host list that includes a
  # class the thing does not run on — would fire immediately and loudly, and
  # teach everyone to skim past it. Graduate once the seeded set is quiet.
  @impl true
  def shadow_until, do: ~U[2026-08-14 00:00:00Z]

  @impl true
  def remediation_hint do
    "A declared ManagedService is not live on this host. The row's `recovery` " <>
      "field names how to bring it back — read it first; for a pinned VM, " <>
      "restarting is often NOT sufficient (B-818: the chat-vm VM's config lives " <>
      "on the rootfs that a restart recreates). For :host_unit, " <>
      "`systemctl status <name>` on the host. For :pinned_vm, `fusebox-ctl list` " <>
      "and the VM's launcher unit. If the service is genuinely retired, set " <>
      "`enabled: false` on the row rather than deleting it."
  end

  @impl true
  def evaluate do
    with {:ok, services} <- safe_read(ManagedService),
         {:ok, facts} <- safe_read(HostFact) do
      findings =
        services
        |> Enum.filter(&(&1.enabled and &1.kind in @evaluated_kinds))
        |> Enum.flat_map(&findings_for(&1, facts, running_vm_index()))

      # Only pay the HAProxy RPCs when Meili is actually reported down somewhere.
      if Enum.any?(findings, &meili_finding?/1),
        do: soften_gated_meili(findings, MeiliReplication.gated_out_hosts()),
        else: findings
    else
      _ -> []
    end
  end

  @meili_unit "meilisearch.service"

  @doc """
  Rewrite each `meilisearch.service` finding on a host in `gated` (hosts whose
  `meili-local` is in HAProxy maintenance) to an `:info` "rolling" finding. Same
  scope key, so it is the same alert row, just quieter. Pure; public for tests.
  """
  @spec soften_gated_meili([Finding.t()], MapSet.t(String.t())) :: [Finding.t()]
  def soften_gated_meili(findings, gated) do
    Enum.map(findings, fn f ->
      if meili_finding?(f) and MapSet.member?(gated, f.metadata["host"]) do
        host = f.metadata["host"]

        %{
          f
          | severity: :info,
            message:
              "Meilisearch on #{host} is out of rotation on purpose (rolling: activation or re-seed in progress; " <>
                "HAProxy meili-local is in maintenance, search is served by the peer): #{f.metadata["reason"]}",
            metadata: Map.put(f.metadata, "planned", true)
        }
      else
        f
      end
    end)
  end

  defp meili_finding?(%Finding{metadata: %{"service" => @meili_unit}}), do: true
  defp meili_finding?(_), do: false

  @doc """
  Findings for one declared service across its hosts.

  Pure given its inputs — `facts` is the HostFact list, `vm_index` is
  `%{server_name => MapSet.of(vm_name)}` or `:unavailable` when kernel truth
  could not be read. Public so the decision matrix is testable without a fleet.
  """
  def findings_for(service, facts, vm_index, now \\ DateTime.utc_now()) do
    Enum.flat_map(service.hosts, fn host ->
      case live?(service, host, facts, vm_index, now) do
        :live -> []
        :unknown -> []
        {:down, why} -> [finding(service, host, why)]
      end
    end)
  end

  # `:unknown` is a first-class answer, and the reason this rule is trustworthy:
  # "I cannot see" must never be reported as "it is down".
  defp live?(%{kind: :host_unit} = service, host, facts, _vm_index, now) do
    case fresh_fact_for(facts, host, now) do
      nil ->
        :unknown

      fact ->
        services_map = ensure_map(fact.services)
        units = services_map |> Map.get("units", %{}) |> ensure_map()

        cond do
          Map.get(units, service.name) == "active" ->
            :live

          # B-1063: the host never asked about this unit, so its absence says
          # nothing about the unit. Fusebox reports the watch-list it actually
          # used; when its fetch of the declared list fails it silently falls
          # back to a built-in set, and every declared unit outside that set
          # drops out of `units`. Reading that as "down" turned one flaky HTTP
          # GET into a fleet-wide false outage for exactly the declared-minus-
          # built-in set (meilisearch + falco), flapping every minute across
          # three hosts on 2026-09-03 and burying a real one. Same principle as
          # the stale-fact and kernel-truth arms: "I was not asked" is
          # :unknown, and :unknown is never :down.
          not watched?(services_map, service.name) ->
            :unknown

          true ->
            case Map.get(units, service.name) do
              nil -> {:down, "not reported by #{host} (unit not present)"}
              state -> {:down, "unit is #{state} on #{host}"}
            end
        end
    end
  end

  defp live?(%{kind: :pinned_vm} = service, host, _facts, vm_index, _now) do
    case vm_index do
      :unavailable ->
        :unknown

      index ->
        names = Map.get(index, host, MapSet.new())

        if MapSet.member?(names, service.name) do
          :live
        else
          {:down, "no `#{service.name}` process in kernel truth on #{host}"}
        end
    end
  end

  defp live?(_service, _host, _facts, _vm_index, _now), do: :unknown

  # Only decidable when the host actually told us what it watched. An older
  # fusebox omits the key entirely — then we cannot tell, and must fall through
  # to the previous behaviour rather than silently going blind on every host.
  defp watched?(services_map, name) do
    case Map.get(services_map, "watched_units") do
      list when is_list(list) -> name in list
      _ -> true
    end
  end

  defp fresh_fact_for(facts, host, now) do
    Enum.find(facts, fn f ->
      f.server_name == host and fresh?(f, now)
    end)
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second) < @stale_threshold_seconds

  defp fresh?(_, _), do: false

  # %{server_name => MapSet.of(vm_name)}, or :unavailable — never a partial map
  # that would read as "these VMs are missing".
  defp running_vm_index do
    case OpsCenter.RunningVms.gather() do
      %{error: nil, vms: vms} when is_list(vms) ->
        Enum.reduce(vms, %{}, fn vm, acc ->
          server = vm["server"]
          name = vm["vm_name"]

          Map.update(acc, server, MapSet.new([name]), &MapSet.put(&1, name))
        end)

      _ ->
        :unavailable
    end
  rescue
    e ->
      Logger.warning("ManagedServiceDown: kernel-truth scan failed: #{Exception.message(e)}")
      :unavailable
  end

  defp finding(service, host, why) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{service.name}/#{host}",
      severity: severity(service.criticality),
      message: "Declared service #{service.name} is not live on #{host}: #{why}",
      metadata: %{
        "service" => service.name,
        "kind" => to_string(service.kind),
        "host" => host,
        "criticality" => to_string(service.criticality),
        "recovery" => service.recovery,
        "owner" => service.owner,
        "reason" => why
      }
    }
  end

  defp severity(:high), do: :critical
  defp severity(:low), do: :info
  defp severity(_), do: :warning

  defp ensure_map(m) when is_map(m), do: m
  defp ensure_map(_), do: %{}
end

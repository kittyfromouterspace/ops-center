defmodule OpsCenter.Agent.AutoApprove do
  @moduledoc """
  B-1611: per-action graduation of agent proposals from "a human approves every
  dispatch" to "policy approves it" — the "gated first, ungated by evidence" path
  B-1599 / the coding-agent service ADR-8 name.

  Config (`config :ops_center, :agent_auto_approve, mode: …, tools: […]`, env
  `AGENT_AUTO_APPROVE_MODE` / `AGENT_AUTO_APPROVE_TOOLS`):

    * `:off` — nothing.
    * `:shadow` (default) — every new guarded, executable proposal is annotated
      with what graduation WOULD do plus the tool's track record (executed /
      failed in the last 30 days), so the approver sees the evidence and the
      decision to graduate is made on it. Status is unchanged — including
      the policy classes below, which shadow reports as `:would_approve`
      (B-4845; `shadow_policy_approvals: true`, env
      `AGENT_AUTO_APPROVE_SHADOW_POLICY=approve`, restores the old behaviour).
    * `:authoritative` — a guarded, executable proposal whose tool is LISTED in
      `tools` is created `:approved` by policy. Unlisted tools behave as today.

  **Dry runs are graduated by construction** (in `:authoritative` mode): a
  proposal whose `dry_run: true` makes it a simulation — `apply_host_updates`
  (`apt-get -s`: no snapshot, no lease, nothing installed) and `reboot_host`
  (recomputes the plan and preconditions, reboots nothing) — is approved by
  policy. It changes nothing, and waiting on a human for it only delayed the
  real, still-gated step: 2026-09-29 every host update sat on a dry-run card
  first. The real apply / reboot stays guarded.

  **A real apt apply is graduated when it only replays a proven dry run**
  (`:authoritative` mode; off with `apply_updates: false` in the config):

    * every package is pinned `name=version` (at most 10);
    * an EXECUTED dry run on the SAME server within 24 h resolved each pin to
      exactly that version (its outcome lists `name from → version`) — what
      apt will do is already known;
    * no package ships a daemon, the kernel, boot, network, access, firewall
      or the database (`@apply_denylist`) — a library upgrade leaves running
      services alone (needrestart only lists them on this fleet), a daemon's
      own postinst would restart it.

  **A no-fix dependency acknowledgement** (`OpsCenter.Agent.NoFixAck`,
  `:authoritative` mode; off with `ack_no_fix: false`): `acknowledge_alert` tagged
  `reason_code: "dep_no_fix"` on a live `dep_vulnerable` alert. It expires by
  itself within a week and the advisory is re-checked then.
  **A standing human-only acknowledgement** (`OpsCenter.Agent.StandingHumanAck`,
  `:authoritative` mode; off with `standing_human_ack: false`): `acknowledge_alert`
  tagged `reason_code: "standing_human"` on an allowlisted human-owned alert
  type open > 24 h. Expires within a week; the coding-agent service digests it weekly.

  **A unit restart outside the database / control / access path**
  (`OpsCenter.Agent.UnitRestart`, B-2456, `:authoritative` mode; off with
  `unit_restart: false`): the Dispatcher's owed-unit fence refuses a restart
  that is no longer needed, at the moment of action.

  **A stale-image rebuild of a multi-host project**
  (`OpsCenter.Agent.ImageRebuildAuto`, B-1599, `:authoritative` mode; off with
  `image_rebuild: false`): `rebuild_guest_image` for a project with an open
  `guest_image_stale` alert and live replicas on at least two servers. A
  single-homed project's rebuild stays with a human, who picks the window.

  The dispatcher's fences stay the safety net: recomputed plan, the fleet
  lease (one host at a time) and the pre-apt ZFS snapshot (boot-time
  rollback). Reboots stay human, with one exception:

  **A reboot inside a human-approved wave** (`OpsCenter.Agent.WaveReboot`,
  B-3046, `:authoritative` mode; off with `wave_reboot: false`): a person
  approved the wave's single `reboot_wave` gate, and the reboot is that
  wave's next host. One click per wave, never one per host.

  Never for anything outside `Policy.executable_tools/0` or not classified
  `:guarded`: forbidden, reconciler-owned and unknown tools are rejected before
  this runs. The dispatch-time fences (VmRecycle, ImageRebuild, the maintenance
  Dispatcher) remain the real safety net, and `ActionDispatch` re-checks
  `policy_approved?/1` at dispatch — so de-listing a tool revokes its pending
  policy approvals too.
  """

  alias OpsCenter.Agent.Deferrals
  alias OpsCenter.Agent.ImageRebuildAuto
  alias OpsCenter.Agent.NoFixAck
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Agent.StandingHumanAck
  alias OpsCenter.Agent.UnitRestart
  alias OpsCenter.Agent.WaveReboot
  alias OpsCenter.Domain.AgentActionProposal

  require Ash.Query

  @reason_prefix "auto-approved by policy (B-1611)"
  @approver "policy:auto-approve"
  @evidence_days 30

  @doc "The approval_reason prefix stamped on a policy approval."
  def reason_prefix, do: @reason_prefix

  @doc "The approved_by_email stamped on a policy approval."
  def approver, do: @approver

  @spec mode() :: :off | :shadow | :authoritative
  def mode do
    case config()[:mode] do
      m when m in [:off, :shadow, :authoritative] -> m
      _ -> :shadow
    end
  end

  @doc "The graduated tools, as strings (config may hold strings or atoms)."
  @spec tools() :: [String.t()]
  def tools, do: Enum.map(config()[:tools] || [], &to_string/1)

  @doc """
  What graduation does for a proposal of `tool_name` under the current config:
  `:approve` (authoritative + listed), `:would_approve` (shadow), or `:no`.
  """
  @spec decision(String.t() | atom(), map() | nil) :: :approve | :would_approve | :no
  def decision(tool_name, tool_args \\ nil)

  def decision(tool_name, tool_args) do
    cond do
      mode() == :off ->
        :no

      # B-2556: an incident restart (a unit needrestart does NOT owe) is always
      # a human's call. First, so no later clause (a graduated tool) can take it.
      UnitRestart.incident?(tool_name, tool_args) ->
        :no

      # B-3224: a deferral or a twice-re-acked alert must not be acked again.
      Deferrals.deferred_proposal?(tool_args) or
          Deferrals.loop?(Map.get(tool_args || %{}, "alert_id")) ->
        :no

      simulation?(tool_name, tool_args) ->
        policy_approve()

      replayed_apply?(tool_name, tool_args) ->
        policy_approve()

      config()[:ack_no_fix] != false and NoFixAck.eligible?(tool_name, tool_args) ->
        policy_approve()

      config()[:standing_human_ack] != false and
          StandingHumanAck.eligible?(tool_name, tool_args) ->
        policy_approve()

      config()[:unit_restart] != false and UnitRestart.eligible?(tool_name, tool_args) ->
        policy_approve()

      config()[:image_rebuild] != false and ImageRebuildAuto.eligible?(tool_name, tool_args) ->
        policy_approve()

      # B-3046: a reboot inside a wave a PERSON approved as a whole.
      config()[:wave_reboot] != false and WaveReboot.eligible?(tool_name, tool_args) ->
        policy_approve()

      true ->
        tool_decision(tool_name)
    end
  end

  # B-4845: a policy-class approval (dry run, replayed apply, allowlisted ack,
  # unit restart, image rebuild, wave reboot) only takes effect in
  # :authoritative mode. In :shadow it is reported as :would_approve, so shadow
  # really is annotate-only. `shadow_policy_approvals: true` keeps the pre-B-4845
  # behaviour for installs that relied on it.
  defp policy_approve do
    if mode() == :authoritative or config()[:shadow_policy_approvals] == true,
      do: :approve,
      else: :would_approve
  end

  @max_auto_packages 10
  @dry_run_max_age_s 24 * 3600
  @apply_denylist ~w(postgresql* patroni* pgbouncer* linux-* grub* systemd* libc6 libc-bin
                     zfs* openssh* wireguard* nftables iptables* netplan* haproxy* falco*
                     docker* containerd* meilisearch* fusebox*)

  @doc """
  True for a real `apply_host_updates` that replays an executed dry run on
  the same server (see moduledoc). Reads recent dry runs; never raises.
  """
  @spec replayed_apply?(String.t() | atom(), map() | nil) :: boolean()
  def replayed_apply?(tool_name, %{} = args) do
    with "apply_host_updates" <- to_string(tool_name),
         true <- config()[:apply_updates] != false,
         false <- simulation?(tool_name, args),
         server when is_binary(server) <- Map.get(args, "server") || Map.get(args, :server),
         [_ | _] = specs <- Map.get(args, "packages") || Map.get(args, :packages),
         {:ok, pins} <- safe_pins(specs) do
      server
      |> recent_dry_run_changes()
      |> Enum.any?(&covers?(&1, pins))
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def replayed_apply?(_tool_name, _args), do: false

  @doc false
  # Pure: `name=version` pins, bounded, none on the denylist.
  def safe_pins(specs) when is_list(specs) and length(specs) <= @max_auto_packages do
    pins =
      Enum.map(specs, fn
        spec when is_binary(spec) ->
          case String.split(spec, "=", parts: 2) do
            [name, version] when name != "" and version != "" -> {name, version}
            _ -> :unpinned
          end

        _ ->
          :unpinned
      end)

    cond do
      :unpinned in pins -> :error
      Enum.any?(pins, fn {name, _} -> denylisted?(name) end) -> :error
      true -> {:ok, pins}
    end
  end

  def safe_pins(_), do: :error

  @doc false
  def denylisted?(name) do
    Enum.any?(@apply_denylist, fn pattern ->
      if String.ends_with?(pattern, "*"),
        do: String.starts_with?(name, String.trim_trailing(pattern, "*")),
        else: name == pattern
    end)
  end

  @doc false
  # Pure: the `name from → to` changes a dry-run outcome reports.
  def dry_run_changes(outcome) when is_binary(outcome) do
    case String.split(outcome, " — ", parts: 2) do
      [_head, list] ->
        list
        |> String.split(", ")
        |> Enum.flat_map(fn item ->
          case String.split(String.trim(item), " ") do
            [name, _from, "→", to] -> [{name, to}]
            _ -> []
          end
        end)
        |> Map.new()

      _ ->
        %{}
    end
  end

  def dry_run_changes(_), do: %{}

  defp covers?(changes, pins), do: Enum.all?(pins, fn {name, v} -> Map.get(changes, name) == v end)

  defp recent_dry_run_changes(server) do
    since = DateTime.shift(DateTime.utc_now(), second: -@dry_run_max_age_s)

    AgentActionProposal
    |> Ash.Query.filter(tool_name == "apply_host_updates" and status == :executed and executed_at > ^since)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(fn p ->
      args = p.tool_args || %{}
      Map.get(args, "server") == server and Map.get(args, "dry_run") == true
    end)
    |> Enum.map(&dry_run_changes(&1.outcome))
  end

  # The tools whose `dry_run: true` executes nothing (see moduledoc).
  @dry_run_tools ~w(apply_host_updates reboot_host)

  @doc "True for a proposal that only simulates (pure)."
  @spec simulation?(String.t() | atom(), map() | nil) :: boolean()
  def simulation?(tool_name, %{} = args) do
    to_string(tool_name) in @dry_run_tools and
      (Map.get(args, "dry_run") == true or Map.get(args, :dry_run) == true)
  end

  def simulation?(_tool_name, _args), do: false

  defp tool_decision(tool_name) do
    with {:ok, tool} <- to_tool(tool_name),
         true <- tool in Policy.executable_tools(),
         %{risk_level: :guarded} <- Policy.classify_proposal(tool) do
      case mode() do
        :authoritative -> if to_string(tool) in tools(), do: :approve, else: :no
        :shadow -> :would_approve
        :off -> :no
      end
    else
      _ -> :no
    end
  end

  @doc """
  True when `proposal` was approved by policy and that approval still holds
  under the CURRENT config (so de-listing a tool revokes it).
  """
  @spec policy_approved?(map()) :: boolean()
  def policy_approved?(%{approved_by_email: @approver, approval_reason: reason, tool_name: tool} = p)
      when is_binary(reason) do
    String.starts_with?(reason, @reason_prefix) and
      decision(tool, Map.get(p, :tool_args)) == :approve
  end

  def policy_approved?(_), do: false

  @doc "The tool's recent dispatch record — the graduation evidence."
  @spec evidence(String.t()) :: %{String.t() => non_neg_integer()}
  def evidence(tool_name) when is_binary(tool_name) do
    since = DateTime.shift(DateTime.utc_now(), day: -@evidence_days)

    AgentActionProposal
    |> Ash.Query.filter(tool_name == ^tool_name and status in [:executed, :failed] and executed_at > ^since)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        %{
          "executed_30d" => Enum.count(rows, &(&1.status == :executed)),
          "failed_30d" => Enum.count(rows, &(&1.status == :failed))
        }

      _ ->
        %{}
    end
  end

  @doc """
  Apply graduation to a freshly authored `:awaiting_approval` proposal. Returns
  the (possibly updated) proposal. Never raises; a failed annotation leaves the
  proposal awaiting a human, which is the safe direction.
  """
  @spec apply(AgentActionProposal.t()) :: AgentActionProposal.t()
  def apply(%AgentActionProposal{status: :awaiting_approval} = proposal) do
    case decision(proposal.tool_name, proposal.tool_args) do
      :no ->
        proposal

      verdict ->
        annotation =
          Map.merge(evidence(proposal.tool_name), %{
            "mode" => to_string(mode()),
            "verdict" => to_string(verdict)
          })

        case AgentActionProposal.graduate(proposal, verdict == :approve, annotation, authorize?: false) do
          {:ok, updated} -> updated
          _ -> proposal
        end
    end
  rescue
    _ -> proposal
  end

  def apply(proposal), do: proposal

  defp to_tool(t) when is_atom(t), do: {:ok, t}

  defp to_tool(t) when is_binary(t) do
    {:ok, String.to_existing_atom(t)}
  rescue
    ArgumentError -> :error
  end

  defp config, do: Application.get_env(:ops_center, :agent_auto_approve, [])
end

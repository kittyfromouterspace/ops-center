defmodule OpsCenter.Domain.RemediationCoverage do
  @moduledoc """
  B-1610: the read-only MCP surface over every registered monitoring rule's
  declared remediation owner (`OpsCenter.Monitoring.Rule.remediation/0`).

  Answers "who fixes this alert type?" without an alert having to fire, and
  gives B-1608's goal a number: `counts.gap` is how many alert types still need
  a human only because no fenced agent primitive exists yet.

  No data layer, no writes, no privilege.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.LogAnalysis.Registry, as: LogRegistry
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rule

  actions do
    action :coverage, :map do
      description """
      B-1610. Every monitoring rule's declared remediation owner: `converger` (a \
      deterministic self-heal already fixes it), `agent` (the infrastructure agent \
      remediates it through the named `action`), `human` (a human by policy: security, \
      majors, logins, capacity) or `gap` (a human today only because no fenced agent \
      primitive exists yet — the `note` names the missing piece). Read-only. Returns \
      `counts` per owner and `rules` (alert_type, owner, action, note).
      """

      run fn _input, _context -> {:ok, coverage()} end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end
  end

  @doc false
  def coverage do
    # B-3223: log rules raise real alerts too; a coverage map that omits them
    # hides the largest class of ownerless alerts on the board.
    rules =
      (Registry.rules() ++ LogRegistry.rules())
      |> Enum.map(fn mod ->
        mod
        |> Rule.remediation_metadata()
        |> Map.put("alert_type", mod |> Module.split() |> List.last() |> Macro.underscore())
      end)
      |> Enum.sort_by(&{&1["owner"], &1["alert_type"]})

    %{
      "counts" => Enum.frequencies_by(rules, & &1["owner"]),
      "rules" => rules
    }
  end
end

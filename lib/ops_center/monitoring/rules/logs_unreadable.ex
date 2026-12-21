defmodule OpsCenter.Monitoring.Rules.LogsUnreadable do
  @moduledoc """
  B-5113: **logs are collected, but ops center cannot read them.**

  Every host's VictoriaLogs has two listeners (B-3079): `:9428` takes logs in
  with select disabled, and the store's `:9429` answers select with basic
  auth. ops center reads with `VICTORIALOGS_SELECT_PASSWORD`. Without it, a
  read falls back to `:9428` and gets 400 "select.disable"; with a wrong one,
  the store answers 401. Either way `get_logs`, `get_vm_logs` and the log
  pages read nothing, while `VictoriaLogsDown` stays quiet because both
  listeners are up. On 2026-12-21 a new installation had never been able to
  read its logs, and nothing said so.

  ## Detection

  One bounded read (`*`, limit 1, last 5 min) per configured host, against
  that host's VictoriaLogs (`Client.query_server/3`, the same path the log
  tools use). It fires only for the two password causes:

    * 400 naming `select.disable` → `:no_password`;
    * 401/403 → `:wrong_password`.

  A refused connection is `VictoriaLogsDown`'s signal and a bad query is not
  a fleet condition, so both stay quiet here.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.VictoriaLogs.Client

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Run the victorialogs Ansible role: it hands the vault's select password to ops center (B-5113)."
    }

  @impl true
  def runbook_path, do: "logs-unreadable.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def shadow_until, do: ~U[2026-12-21 00:00:00Z]

  @impl true
  def remediation_hint do
    "ops center cannot read logs: it has no (or a wrong) VICTORIALOGS_SELECT_PASSWORD. Run " <>
      "`ansible-playbook playbooks/site.yml -t victorialogs`; the role hands the vault's password to " <>
      "ops center, which checks it against the store and restarts once to load it. Runbook: logs-unreadable.md."
  end

  @impl true
  def evaluate do
    FirecrackerManager.configured_servers()
    |> Enum.map(&{&1, Client.query_server(&1, "*", limit: 1, start: "5m")})
    |> findings()
  rescue
    _ -> []
  end

  @doc "Pure: the password cause behind a read result, or nil."
  @spec classify(term()) :: :no_password | :wrong_password | nil
  def classify({:error, {:http, 400, body}}) when is_binary(body) do
    if String.contains?(body, "select.disable"), do: :no_password
  end

  def classify({:error, {:http, status, _body}}) when status in [401, 403], do: :wrong_password
  def classify(_), do: nil

  @doc "Pure: one finding per host whose read failed for a password cause."
  @spec findings([{String.t(), term()}]) :: [Finding.t()]
  def findings(results) do
    for {server, result} <- results, cause = classify(result), cause != nil do
      %Finding{
        rule_module: __MODULE__,
        scope_key: server,
        severity: :warning,
        message: "ops center cannot read logs on #{server}: #{what(cause)} (B-5113)",
        metadata: %{
          "server" => server,
          "cause" => Atom.to_string(cause),
          "recommended_action" =>
            "Run the victorialogs Ansible role (site.yml -t victorialogs): it hands the vault's " <>
              "select password to ops center. See runbook logs-unreadable.md."
        }
      }
    end
  end

  defp what(:no_password), do: "it has no VictoriaLogs select password, so reads hit the insert-only listener"

  defp what(:wrong_password), do: "the log store rejected its VictoriaLogs select password"
end

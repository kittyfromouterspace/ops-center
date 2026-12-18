defmodule OpsCenter.Monitoring.Rules.RebootWaveAborted do
  @moduledoc """
  B-3046 (B-3041 requirement 6): a reboot wave that ABORTED is an alert, not a
  log line.

  `Maintenance.RebootWave` stops the whole wave on the first failed assertion
  and records why on the row. Before this rule, that record was only visible to
  someone who opened /reboot-waves; the kernel debt it was clearing stayed owed
  and `host_updates_pending` looked exactly as it did before anyone tried.

  Fires while the MOST RECENT real wave is `:aborted` (aborted within the last
  #{7} days), naming the abort reason and the host it stopped on. It clears by
  itself the moment a newer real wave starts — the resume is the remediation,
  and a resume re-runs every precondition from live facts.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.RebootWave
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  @lookback_days 7

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note:
        "A coded precondition failed mid-wave (no Patroni candidate, nftables not attested, a " <>
          "host that did not prove its new kernel, a rejected approval). Fix the named cause, " <>
          "then start_reboot_wave again: the new wave is rebuilt from live facts."
    }

  @impl true
  def runbook_path, do: "host-updates-pending.md"

  @impl true
  def route, do: :notify

  @impl true
  def remediation_hint do
    "Read the wave's abort_reason (reboot_wave_status or /reboot-waves). Fix that cause, then " <>
      "call start_reboot_wave(dry_run: true) to confirm every host passes, and start the real " <>
      "wave again. Hosts already on the new kernel are not targets, so the resume cannot " <>
      "reboot them twice."
  end

  @impl true
  def evaluate do
    case latest_real() do
      %RebootWave{status: :aborted} = wave -> if recent?(wave), do: [finding(wave)], else: []
      _ -> []
    end
  end

  @doc false
  def finding(%RebootWave{} = wave) do
    stopped = Enum.find(wave.hosts || [], &(&1["state"] == "aborted"))
    server = stopped && stopped["server"]

    %Finding{
      rule_module: __MODULE__,
      scope_key: "reboot_wave",
      severity: :warning,
      message:
        "Reboot wave #{wave.id} ABORTED" <>
          if(server, do: " on #{server}", else: "") <>
          ": #{wave.abort_reason}. No further host was touched; the kernel debt it was clearing is still owed.",
      metadata: %{
        "wave_id" => wave.id,
        "server" => server,
        "abort_reason" => wave.abort_reason,
        "target_key" => wave.target_key
      }
    }
  end

  defp latest_real do
    RebootWave
    |> Ash.Query.filter(dry_run == false)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, wave} -> wave
      _ -> nil
    end
  end

  defp recent?(%{completed_at: %DateTime{} = at}), do: DateTime.diff(DateTime.utc_now(), at, :day) <= @lookback_days

  defp recent?(_), do: true
end

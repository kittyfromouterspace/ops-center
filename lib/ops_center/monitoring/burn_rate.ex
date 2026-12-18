defmodule OpsCenter.Monitoring.BurnRate do
  @moduledoc """
  Burn-rate computation for SLI-based alerting (proposal §8.3).

  The SRE Workbook recommends multi-window, multi-burn-rate alerts:

  | Burn rate | Short window | Long window | Tier     |
  |-----------|--------------|-------------|----------|
  | 14.4×     | 5 min        | 1 h         | page     |
  | 6×        | 30 min       | 6 h         | page     |
  | 3×        | 2 h          | 24 h        | notify   |
  | 1×        | 24 h         | 72 h        | dashboard|

  Rules call `evaluate/3` to check if an SLI is burning at or above a
  given rate. Returns `{:burning, rate, context}` or `:ok`.

  ## Usage in rules

      def evaluate do
        findings = detect_symptoms()

        Enum.map(findings, fn f ->
          case BurnRate.evaluate(:health_check, f.scope_key, :page) do
            {:burning, rate, _} -> %{f | metadata: Map.put(f.metadata, "burn_rate", rate)}
            :ok -> f
          end
        end)
      end
  """

  alias OpsCenter.Monitoring.SliWindow

  @burn_rates %{
    page: [
      %{rate: 14.4, short_window: 5, long_window: 60},
      %{rate: 6.0, short_window: 30, long_window: 360}
    ],
    notify: [
      %{rate: 3.0, short_window: 120, long_window: 1440}
    ],
    dashboard: [
      %{rate: 1.0, short_window: 1440, long_window: 4320}
    ]
  }

  @doc """
  Evaluate whether the given SLI is burning at the specified tier.

  Returns `{:burning, rate, %{short_rate: float, long_rate: float}}` if
  both the short and long windows are burning at or above the threshold.
  Returns `:ok` otherwise.

  ## Examples

      BurnRate.evaluate(:health_check, "ops_center", :page)
      #=> {:burning, 14.4, %{short_rate: 15.2, long_rate: 14.8}}
  """
  @spec evaluate(atom(), term(), :page | :notify | :dashboard) ::
          {:burning, float(), map()} | :ok
  def evaluate(sli, scope, tier) do
    windows = Map.get(@burn_rates, tier, [])

    Enum.find_value(windows, :ok, fn window ->
      case check_windows(sli, scope, window) do
        {:burning, context} -> {:burning, window.rate, context}
        :ok -> nil
      end
    end)
  end

  @doc """
  Get the current burn rate for an SLI/scope over a specific window.
  """
  @spec current_rate(atom(), term(), pos_integer()) :: {:ok, float()} | {:error, term()}
  def current_rate(sli, scope, window_minutes) do
    SliWindow.burn_rate(sli, scope, window_minutes)
  end

  ## Private

  defp check_windows(sli, scope, %{short_window: sw, long_window: lw, rate: threshold}) do
    with {:ok, short_rate} <- SliWindow.burn_rate(sli, scope, sw),
         {:ok, long_rate} <- SliWindow.burn_rate(sli, scope, lw),
         true <- short_rate >= threshold and long_rate >= threshold do
      {:burning, %{short_rate: short_rate, long_rate: long_rate, threshold: threshold}}
    else
      _ -> :ok
    end
  end
end

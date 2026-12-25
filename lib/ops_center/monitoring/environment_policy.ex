defmodule OpsCenter.Monitoring.EnvironmentPolicy do
  @moduledoc """
  B-64: alert policy per environment (B-5260 `Project.environment`).

  **A test environment pages only for a total outage.** Its alerts still
  reach the board and still notify, but a `:page` route becomes `:notify`,
  except for the outage kinds in `outage_alert_types/0` (owner decision
  2026-12-25: `all_replicas_down`, every replica of the project down):

    * the per-alert path (`Monitoring.upsert_finding/3`) caps the rule's tier
      by the attributed project's environment (`cap_route/2`) and records
      `environment` and `tier_capped_from` in the alert's metadata;
    * the situation path (`Insight.SituationNotifier`) sends a P1 whose
      projects are all test as a notify (`max_route/1`).

  Live, unset and unattributed alerts are routed exactly as before.

  **Per-environment thresholds** (`threshold/3`, `threshold_for_slug/3`):

      config :ops_center, OpsCenter.Monitoring.EnvironmentPolicy,
        thresholds: %{test: %{error_rate_min_count: 50, log_silence_min_daily_lines: 500}}

  Keys in use: `:error_rate_min_count`, `:error_rate_spike_multiplier`
  (`LogAnalysis.Rules.ErrorRateSpike`) and `:log_silence_min_daily_lines`
  (`Monitoring.Rules.LogShippingSilent`). Nothing is configured by default,
  so every rule keeps its constant, and with nothing configured no lookup
  touches the database.
  """

  alias OpsCenter.Domain.Project

  require Ash.Query

  @type environment :: :test | :live | nil
  @type route :: :page | :notify | :dashboard

  # A test project's total outage still pages (owner, 2026-12-25).
  @outage_alert_types ["all_replicas_down"]

  @doc "Alert types that page even on a test environment: a total outage."
  @spec outage_alert_types() :: [String.t()]
  def outage_alert_types, do: @outage_alert_types

  @doc """
  The route an alert of this environment may take: on `:test`, `:page`
  becomes `:notify` unless `alert_type` is an outage.
  """
  @spec cap_route(route(), environment(), atom() | String.t() | nil) :: route()
  def cap_route(route, environment, alert_type \\ nil)

  def cap_route(:page, :test, alert_type) do
    if outage?(alert_type), do: :page, else: :notify
  end

  def cap_route(route, _environment, _alert_type), do: route

  @doc """
  The highest route for a situation over these projects' environments:
  `:notify` when there is at least one and all are `:test`, else `:page`.
  A situation whose entities include an outage alert (`alert_type:<type>`)
  always may page.
  """
  @spec max_route([environment()], [String.t()]) :: :page | :notify
  def max_route(environments, entities \\ [])

  def max_route([_ | _] = environments, entities) do
    cond do
      Enum.any?(entities || [], &outage_entity?/1) -> :page
      Enum.all?(environments, &(&1 == :test)) -> :notify
      true -> :page
    end
  end

  def max_route(_, _entities), do: :page

  defp outage?(nil), do: false
  defp outage?(type), do: to_string(type) in @outage_alert_types

  defp outage_entity?("alert_type:" <> type), do: type in @outage_alert_types
  defp outage_entity?(_), do: false

  @doc "A threshold for `environment`, or `default` when none is configured."
  @spec threshold(atom(), environment(), term()) :: term()
  def threshold(key, environment, default) do
    case thresholds() do
      %{^environment => %{^key => value}} when not is_nil(environment) -> value
      _ -> default
    end
  end

  @doc """
  `threshold/3` for a project slug (a log `service`). Reads the project's
  environment only when some threshold is configured.
  """
  @spec threshold_for_slug(atom(), String.t() | nil, term()) :: term()
  def threshold_for_slug(key, slug, default) do
    if thresholds() == %{} or not is_binary(slug) do
      default
    else
      threshold(key, Map.get(environments_for_slugs([slug]), slug), default)
    end
  end

  @doc "`%{slug => environment}` for the slugs whose project has one."
  @spec environments_for_slugs([String.t()]) :: %{String.t() => :test | :live}
  def environments_for_slugs([]), do: %{}

  def environments_for_slugs(slugs) when is_list(slugs) do
    Project
    |> Ash.Query.filter(slug in ^slugs and not is_nil(environment))
    |> Ash.Query.select([:slug, :environment])
    |> Ash.read!(authorize?: false)
    |> Map.new(&{&1.slug, &1.environment})
  end

  @doc "The environment of a project by id, or nil."
  @spec environment_of_project_id(String.t() | nil) :: environment()
  def environment_of_project_id(id) when is_binary(id) do
    case Ash.get(Project, id, authorize?: false) do
      {:ok, %{environment: env}} -> env
      _ -> nil
    end
  end

  def environment_of_project_id(_), do: nil

  defp thresholds do
    :ops_center
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:thresholds, %{})
  end
end

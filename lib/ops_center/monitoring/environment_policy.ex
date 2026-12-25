defmodule OpsCenter.Monitoring.EnvironmentPolicy do
  @moduledoc """
  B-64: alert policy per environment (B-5260 `Project.environment`).

  **A test environment never pages.** Its alerts still reach the board and
  still notify, but a `:page` route becomes `:notify`:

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

  @doc "The route an alert of this environment may take: `:test` never pages."
  @spec cap_route(route(), environment()) :: route()
  def cap_route(:page, :test), do: :notify
  def cap_route(route, _environment), do: route

  @doc """
  The highest route for a situation over these projects' environments:
  `:notify` when there is at least one and all are `:test`, else `:page`.
  """
  @spec max_route([environment()]) :: :page | :notify
  def max_route([_ | _] = environments) do
    if Enum.all?(environments, &(&1 == :test)), do: :notify, else: :page
  end

  def max_route(_), do: :page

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

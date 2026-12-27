defmodule OpsCenterWeb.CostAllocationLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.CostAllocation.Aggregator
  alias OpsCenter.CostAllocation.CostAllocation
  alias OpsCenter.CostAllocation.CostModel
  alias OpsCenter.CostAllocation.Period

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         socket
         |> assign(page_title: OpsCenterWeb.Nav.title(:cost_allocation))
         |> assign(config: CostModel.config())
         |> assign(months: persisted_months())
         |> load_default_month()}
    end
  end

  @impl true
  def handle_event("select_month", %{"month" => spec}, socket) do
    {:noreply, load_month(socket, spec)}
  end

  # ---- data loading -------------------------------------------------------

  # B-5395: the previous month is the last complete one, but it is only
  # stored once the installation has lived through a month end. Until then
  # the current month is the only one with numbers.
  defp load_default_month(socket) do
    load_month(socket, if(socket.assigns.months == [], do: "current", else: "previous"))
  end

  defp load_month(socket, spec) do
    {:ok, period} = Period.resolve(spec)
    {rows, source} = fetch_rows(period)

    rows =
      rows
      |> Enum.map(&normalize_row/1)
      |> Enum.sort_by(& &1.monthly_cost_cents, :desc)

    socket
    |> assign(selected: spec)
    |> assign(period: period)
    |> assign(source: source)
    |> assign(rows: rows)
    |> assign(total_cents: Enum.sum(Enum.map(rows, & &1.monthly_cost_cents)))
  end

  # Current, in-progress month is not yet persisted — compute it live (no write).
  defp fetch_rows(period) do
    if period.start_date == Date.beginning_of_month(Date.utc_today()) do
      records =
        CostModel.allocate(
          Aggregator.usage_for_period(period),
          Aggregator.declared_ram_by_group(),
          period.start_date,
          period.end_date
        )

      {records, :computed}
    else
      # authz: fleet-operator only (require_infrastructure_access in mount)
      {:ok, rows} = CostAllocation.for_period(period.start_date, authorize?: false)
      {rows, :persisted}
    end
  end

  # Persisted rows are Ash structs (atom attrs, string-keyed snapshot); computed
  # rows are plain maps with atom keys. Map.get works on both — flatten to one shape.
  defp normalize_row(row) do
    snapshot = Map.get(row, :source_snapshot_json) || %{}

    %{
      mission_group: Map.get(row, :mission_group),
      monthly_cost_cents: Map.get(row, :monthly_cost_cents) || 0,
      cpu_seconds: Map.get(row, :cpu_seconds) || 0,
      mem_footprint_mb: Map.get(row, :mem_footprint_mb) || 0,
      read_bytes: Map.get(row, :read_bytes) || 0,
      write_bytes: Map.get(row, :write_bytes) || 0,
      currency: Map.get(row, :currency) || "EUR",
      weight_basis: Map.get(snapshot, "weight_basis"),
      share: Map.get(snapshot, "share") || 0,
      absorbed: Map.get(snapshot, "absorbed") == true
    }
  end

  defp persisted_months do
    # authz: fleet-operator only (require_infrastructure_access in mount)
    case CostAllocation.list(authorize?: false) do
      {:ok, rows} ->
        rows
        |> Enum.map(& &1.period_start)
        |> Enum.uniq()
        |> Enum.sort({:desc, Date})

      _ ->
        []
    end
  end

  # ---- render -------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:cost_allocation)}
      subtitle="Each mission's share of server costs, weighted by memory."
    />

    <div class="cyber-card p-4 mb-4">
      <div class="text-xs text-base-content/40 uppercase mb-2">Billing month</div>
      <div class="flex flex-wrap gap-2">
        <button
          id="cost-month-previous"
          class={month_btn_class(@selected == "previous")}
          phx-click="select_month"
          phx-value-month="previous"
        >
          Previous month
        </button>
        <button
          id="cost-month-current"
          class={month_btn_class(@selected == "current")}
          phx-click="select_month"
          phx-value-month="current"
        >
          Current (in progress)
        </button>
        <button
          :for={month <- @months}
          class={month_btn_class(@selected == month_label(month))}
          phx-click="select_month"
          phx-value-month={month_label(month)}
        >
          {month_label(month)}
        </button>
      </div>
    </div>

    <div class="cyber-card p-5 mb-4">
      <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
        <div>
          <div class="text-xs text-base-content/40 uppercase">Month</div>
          <div id="cost-month" class="font-mono text-lg text-primary/90">{@period.label}</div>
        </div>
        <div>
          <div class="text-xs text-base-content/40 uppercase">Data source</div>
          <div>
            <span class={["badge badge-sm font-mono", source_badge(@source)]}>
              {source_label(@source)}
            </span>
          </div>
        </div>
        <div>
          <div class="text-xs text-base-content/40 uppercase">Total recharge</div>
          <div class="font-mono text-lg text-secondary/90">
            {money(@total_cents, currency_code(@config))}
          </div>
        </div>
      </div>
      <p class="text-xs text-base-content/40 mt-3">
        Model: compute pool {money(pool_cents(@config), currency_code(@config))} / mo
        · Meilisearch → {@config[:meili_group]} carve-out · currency {currency_code(@config)}
      </p>
    </div>

    <div :if={@rows == []} id="cost-empty">
      <.empty_state
        message={"No usage recorded for #{@period.label} yet."}
        icon_name="hero-banknotes"
        class="cyber-card"
      >
        <:action>
          Usage is measured while missions run. Numbers show here once a mission has been running
          for a while<span :if={@selected != "current"}>; the current month may already have some</span>.
        </:action>
      </.empty_state>
    </div>

    <div :if={@rows != []} class="cyber-card p-0 overflow-x-auto">
      <table class="table table-sm font-mono">
        <thead>
          <tr class="text-xs uppercase text-base-content/40">
            <th>Mission group</th>
            <th>Weight basis</th>
            <th class="text-right">RAM (GB)</th>
            <th class="text-right">Share</th>
            <th class="text-right">CPU-hrs</th>
            <th class="text-right">IO (GB)</th>
            <th class="text-right">Recharge</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td class="text-base-content/80">{row.mission_group}</td>
            <td>
              <span class={["badge badge-xs", basis_badge(row.weight_basis)]}>
                {row.weight_basis || "—"}
              </span>
            </td>
            <td class="text-right text-base-content/70">{one_dp(row.mem_footprint_mb / 1024)}</td>
            <td class="text-right text-base-content/70">{one_dp(row.share * 100)}%</td>
            <td class="text-right text-base-content/70">{one_dp(row.cpu_seconds / 3600)}</td>
            <td class="text-right text-base-content/70">
              {one_dp((row.read_bytes + row.write_bytes) / 1_073_741_824)}
            </td>
            <td class="text-right">
              <span :if={absorbed?(row)} class="badge badge-xs badge-ghost">absorbed</span>
              <span :if={!absorbed?(row)} class="text-secondary/90">
                {money(row.monthly_cost_cents, row.currency)}
              </span>
            </td>
          </tr>
        </tbody>
        <tfoot>
          <tr class="border-t border-base-content/20 font-bold">
            <td colspan="6" class="text-right text-base-content/60 uppercase text-xs">Total</td>
            <td class="text-right text-secondary/90">
              {money(@total_cents, currency_code(@config))}
            </td>
          </tr>
        </tfoot>
      </table>
    </div>
    """
  end

  # ---- view helpers -------------------------------------------------------

  defp absorbed?(row), do: row.monthly_cost_cents == 0 and row.absorbed

  defp month_label(%Date{} = date) do
    "#{date.year}-#{String.pad_leading(Integer.to_string(date.month), 2, "0")}"
  end

  defp month_btn_class(true), do: "btn btn-xs btn-primary font-mono"
  defp month_btn_class(false), do: "btn btn-xs btn-outline font-mono"

  defp source_label(:persisted), do: "persisted"
  defp source_label(:computed), do: "computed live"

  defp source_badge(:persisted), do: "badge-success"
  defp source_badge(:computed), do: "badge-warning"

  defp basis_badge("usage"), do: "badge-primary"
  defp basis_badge(_), do: "badge-ghost badge-outline"

  defp currency_code(config), do: config[:currency] || "EUR"

  defp pool_cents(config), do: round((config[:compute_pool] || 0) * 100)

  # (catch-all removed: Elixir 1.20's type system proves callers only pass
  # numbers, so the "0.0" fallback was unreachable)
  defp one_dp(n) when is_number(n), do: :erlang.float_to_binary(n / 1, decimals: 1)

  defp money(cents, currency) when is_integer(cents) do
    amount = :erlang.float_to_binary(cents / 100, decimals: 2)

    case currency do
      "EUR" -> "€#{amount}"
      "USD" -> "$#{amount}"
      "GBP" -> "£#{amount}"
      code -> "#{code} #{amount}"
    end
  end
end

defmodule OpsCenterWeb.AppMetricsComponents do
  @moduledoc """
  B-3252: the METRICS tab — the private metrics a project pushes over its
  capability grant (`OpsCenter.AppMetrics`). Rendered only inside MissionLive,
  whose `require_project_access/2` admits platform admins and users (the
  internal team) plus the project's members; a mission user of another project
  never reaches it. Same rule as every other mission tab.

  The project's own metrics come first; the library's built-in BEAM and
  collector-health series (`beam_*`, `opscenter_*`) are folded underneath. One row
  per series, one column per replica that reported it (gauges computed from
  the app's database read the same on every replica; BEAM gauges differ).
  """

  use Phoenix.Component

  alias OpsCenterWeb.TrafficComponents

  attr :rows, :list, default: nil
  attr :project, :map, required: true

  def metrics_panel(assigns) do
    rows = assigns.rows || []
    {library, own} = Enum.split_with(rows, &library_series?/1)

    assigns =
      assign(assigns,
        own: group(own),
        library: group(library),
        replicas: rows |> Enum.map(&replica/1) |> Enum.uniq() |> Enum.sort(),
        errors: Enum.filter(library, &(&1.name == "opscenter_collector_errors"))
      )

    ~H"""
    <div class="space-y-4" id="metrics-panel">
      <div class="flex flex-wrap items-center gap-2">
        <span class="text-xs text-base-content/50">
          Private metrics pushed by {@project.slug} over its capability grant · latest value per replica, last hour
        </span>
        <button phx-click="metrics_refresh" class="btn btn-xs btn-ghost ml-auto">REFRESH</button>
      </div>

      <div
        :if={@rows == []}
        class="cyber-card p-4 text-xs text-base-content/60 space-y-1"
        id="metrics-empty"
      >
        <p>No metrics received in the last hour.</p>
        <p>
          A project pushes metrics once it runs ops_center_runtime with the MetricsPusher (B-3253) AND has capability
          grants switched on (`CAPABILITY_GRANTS=enabled`, B-3250) — pushes made with the shared fleet bearer are
          refused by design. Declare business metrics with `config :ops_center_runtime, :metrics_collectors, [...]`.
        </p>
      </div>

      <div
        :if={@errors != []}
        class="cyber-card p-3 text-xs text-warning"
        id="metrics-collector-errors"
      >
        ⚠ A collector failed or timed out on its last push:
        <span :for={e <- @errors} class="font-mono ml-1">{e.labels["collector"]}</span>
      </div>

      <.series_table
        :if={@own != []}
        title="Project metrics"
        series={@own}
        replicas={@replicas}
        id="metrics-own"
      />

      <p :if={@rows != [] and @own == []} class="text-xs text-base-content/50 italic">
        Only the built-in BEAM series so far — the project has not declared its own collectors yet.
      </p>

      <details :if={@library != []} class="cyber-card p-4" id="metrics-library">
        <summary class="cursor-pointer text-sm font-semibold">Runtime (BEAM) · built-in</summary>
        <div class="mt-2">
          <.series_table series={@library} replicas={@replicas} id="metrics-library-table" />
        </div>
      </details>
    </div>
    """
  end

  # ── user-development trends (B-3244) ──────────────────────────────────────

  # Curated charts over the cross-project KPI names (B-3244's naming
  # convention). A chart renders only when the project reports at least one of
  # its series; everything else is in "Every series" underneath.
  @kpi_charts [
    {"Users", "users_total — accounts at the end of each day", [{"users_total", "", "Users"}]},
    {"Active users", "distinct users seen in the trailing day / week / month",
     [
       {"active_users", "window=day", "Day"},
       {"active_users", "window=week", "Week"},
       {"active_users", "window=month", "Month"}
     ]},
    {"Signups", "new accounts in the trailing day / week",
     [{"signups", "window=day", "Day"}, {"signups", "window=week", "Week"}]},
    {"Paying users", "paying_users at the end of each day", [{"paying_users", "", "Paying"}]},
    {"Page views", "in-app views per UTC day, every route, incl. LiveView navigation (B-3245)",
     [{"page_views_all", "", "Views"}, {"visitors", "", "Visitors"}]}
  ]

  attr :trends, :map, default: nil

  def trends_panel(assigns) do
    trends = assigns.trends || %{range: "30d", days: [], series: []}
    {_library, own} = Enum.split_with(trends.series, &library_series?/1)
    index = own |> Map.new(&{{&1.name, &1.labels_key}, &1}) |> put_page_view_total(own)

    charts =
      for {title, note, specs} <- @kpi_charts,
          lines =
            specs
            |> Enum.with_index(1)
            |> Enum.flat_map(fn {{name, key, label}, slot} ->
              case Map.get(index, {name, key}) do
                nil -> []
                s -> [%{slot: slot, label: label, series: s}]
              end
            end),
          lines != [] do
        %{title: title, note: note, lines: lines, id: "kpi-" <> slugify(title)}
      end

    assigns =
      assign(assigns,
        trends: trends,
        own: own,
        tiles: kpi_tiles(index),
        charts: charts,
        groups:
          own
          |> Enum.group_by(& &1.name)
          |> Enum.sort_by(&elem(&1, 0))
      )

    ~H"""
    <div class="cyber-card p-4 space-y-4 traffic-viz" id="metrics-trends">
      <div class="flex flex-wrap items-center gap-2">
        <h3 class="text-sm font-semibold">User development</h3>
        <span class="text-xs text-base-content/50">
          closing value per day (UTC) · kept beyond the 35-day minute retention
        </span>
        <div class="join ml-auto">
          <button
            :for={r <- OpsCenter.AppMetrics.trend_ranges()}
            phx-click="metrics_range"
            phx-value-range={r}
            class={["btn btn-xs join-item", r == @trends.range && "btn-primary"]}
          >
            {r}
          </button>
        </div>
      </div>

      <p :if={@own == []} class="text-xs text-base-content/60" id="metrics-trends-empty">
        Not reporting yet. Daily history starts with the first hourly fold after the project pushes its
        own metrics. BEAM runtime series are not kept as history.
      </p>

      <div :if={@tiles != []} class="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-6 gap-2">
        <div :for={t <- @tiles} class="cyber-card p-3" id={"kpi-tile-#{t.id}"}>
          <div class="text-xs text-base-content/60">{t.label}</div>
          <div class="text-lg font-semibold font-mono">{t.value}</div>
          <div :if={t.note} class="text-xs text-base-content/40">{t.note}</div>
        </div>
      </div>

      <div :for={c <- @charts} id={c.id}>
        <.kpi_chart chart={c} days={@trends.days} />
      </div>

      <details :if={@own != []} class="mt-2" id="metrics-every-series">
        <summary class="cursor-pointer text-sm font-semibold">
          Every series · {length(@own)}
        </summary>
        <div class="mt-3 grid grid-cols-1 lg:grid-cols-2 gap-3">
          <div :for={{name, series} <- @groups} class="cyber-card p-3">
            <div class="text-xs font-mono font-semibold mb-1">{name}</div>
            <table class="table table-xs">
              <tbody>
                <tr :for={s <- series |> Enum.sort_by(&(-(&1.latest || 0))) |> Enum.take(12)}>
                  <td class="font-mono text-base-content/70 w-2/5 truncate max-w-0">
                    {if s.labels_key == "", do: "—", else: s.labels_key}
                  </td>
                  <td class="w-2/5">
                    <.trend_spark values={s.values} label={"#{name} #{s.labels_key}"} />
                  </td>
                  <td class="text-right font-mono">{format_value(s.latest, s.unit)}</td>
                </tr>
              </tbody>
            </table>
            <p :if={length(series) > 12} class="text-xs text-base-content/40 italic">
              + {length(series) - 12} more label sets (smallest latest values)
            </p>
          </div>
        </div>
      </details>
    </div>
    """
  end

  # page_views is one series per route; the chart and the tile want the day's
  # total across routes. A day no route reported stays nil, not 0.
  defp put_page_view_total(index, own) do
    case Enum.filter(own, &(&1.name == "page_views")) do
      [] ->
        index

      [first | _] = routes ->
        values =
          routes
          |> Enum.map(& &1.values)
          |> Enum.zip_with(fn day ->
            case Enum.reject(day, &is_nil/1) do
              [] -> nil
              vs -> Enum.sum(vs)
            end
          end)

        total = %{
          first
          | name: "page_views_all",
            labels_key: "",
            labels: %{},
            values: values,
            latest: values |> Enum.reject(&is_nil/1) |> List.last()
        }

        Map.put(index, {"page_views_all", ""}, total)
    end
  end

  defp kpi_tiles(index) do
    latest = fn name, key ->
      case Map.get(index, {name, key}) do
        nil -> nil
        s -> s.latest
      end
    end

    dau = latest.("active_users", "window=day")
    mau = latest.("active_users", "window=month")

    [
      {"users", "Users", latest.("users_total", ""), growth_note(Map.get(index, {"users_total", ""}))},
      {"dau", "Daily active", dau, nil},
      {"wau", "Weekly active", latest.("active_users", "window=week"), nil},
      {"mau", "Monthly active", mau, nil},
      {"stickiness", "Stickiness", stickiness(dau, mau), "daily ÷ monthly active"},
      {"signups-week", "Signups, 7 days", latest.("signups", "window=week"), nil},
      {"paying", "Paying users", latest.("paying_users", ""), nil},
      {"page-views", "Page views", latest.("page_views_all", ""), "latest day, every route"}
    ]
    |> Enum.reject(fn {_, _, v, _} -> is_nil(v) end)
    |> Enum.map(fn {id, label, v, note} ->
      %{
        id: id,
        label: label,
        value: if(is_binary(v), do: v, else: format_value(v, nil)),
        note: note
      }
    end)
  end

  defp stickiness(dau, mau) when is_number(dau) and is_number(mau) and mau > 0, do: "#{round(dau / mau * 100)}%"

  defp stickiness(_, _), do: nil

  # "+12 over the range" from the first to the last reported day.
  defp growth_note(nil), do: nil

  defp growth_note(%{values: values}) do
    case Enum.reject(values, &is_nil/1) do
      [first | [_ | _] = rest] ->
        d = round(List.last(rest) - first)
        if d >= 0, do: "+#{d} over the range", else: "−#{abs(d)} over the range"

      _ ->
        "first day of history"
    end
  end

  attr :chart, :map, required: true
  attr :days, :list, required: true

  defp kpi_chart(assigns) do
    n = length(assigns.days)

    max = assigns.chart.lines |> Enum.flat_map(& &1.series.values) |> chart_max()

    lines =
      Enum.map(assigns.chart.lines, fn l ->
        Map.merge(l, %{
          path: TrafficComponents.line_path(l.series.values, max, n),
          dots: isolated_points(l.series.values, max, n)
        })
      end)

    assigns =
      assign(assigns,
        n: n,
        max: max,
        lines: lines,
        hits: chart_hits(assigns.days, assigns.chart.lines)
      )

    ~H"""
    <div class="flex items-center gap-3 mb-2 flex-wrap">
      <h4 class="text-sm font-semibold">{@chart.title}</h4>
      <span class="text-xs text-base-content/50">{@chart.note}</span>
      <span
        :for={l <- @lines}
        :if={length(@lines) > 1}
        class="flex items-center gap-1 text-xs text-base-content/70"
      >
        <span class={"inline-block w-3 h-3 rounded-sm tv-swatch-#{l.slot}"}></span>
        {l.label}
        <span class="font-mono text-base-content/50">{format_value(l.series.latest, l.series.unit)}</span>
      </span>
    </div>
    <div class="flex gap-2">
      <div class="flex flex-col justify-between text-xs font-mono text-base-content/50 text-right w-12 shrink-0 h-32">
        <span>{TrafficComponents.compact(@max)}</span>
        <span>{TrafficComponents.compact(div(@max, 2))}</span>
        <span>0</span>
      </div>
      <div class="flex-1 min-w-0">
        <svg
          viewBox="0 0 1000 160"
          preserveAspectRatio="none"
          class="w-full h-32 block"
          role="img"
          aria-label={"#{@chart.title}, daily, #{@n} days"}
        >
          <line
            :for={y <- [0, 80, 159]}
            x1="0"
            x2="1000"
            y1={y}
            y2={y}
            class="tv-grid"
            vector-effect="non-scaling-stroke"
          />
          <%= for l <- @lines do %>
            <path
              :if={l.path}
              d={l.path}
              class={"tv-line-#{l.slot}"}
              vector-effect="non-scaling-stroke"
            />
            <path
              :for={d <- l.dots}
              d={d}
              class={"tv-dot-#{l.slot}"}
              vector-effect="non-scaling-stroke"
            />
          <% end %>
          <g :for={h <- @hits} class="tv-hit">
            <title>{h.title}</title>
            <rect x={h.x} y="0" width={h.w} height="160" fill="transparent" />
            <line
              x1={h.cx}
              x2={h.cx}
              y1="0"
              y2="160"
              class="tv-crosshair"
              vector-effect="non-scaling-stroke"
            />
          </g>
        </svg>
        <div class="flex justify-between text-xs font-mono text-base-content/50 mt-1">
          <span>{day_label(List.first(@days))}</span>
          <span>{day_label(List.last(@days))} UTC</span>
        </div>
      </div>
    </div>
    <details class="mt-1">
      <summary class="cursor-pointer text-xs text-base-content/50">Table</summary>
      <table class="table table-xs mt-1">
        <thead>
          <tr>
            <th>Day</th>
            <th :for={l <- @lines} class="text-right">{l.label}</th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={{day, i} <- @days |> Enum.with_index() |> Enum.reverse()}
            :if={reported?(@lines, i)}
          >
            <td class="font-mono">{Date.to_iso8601(day)}</td>
            <td :for={l <- @lines} class="text-right font-mono">
              {format_value(Enum.at(l.series.values, i), l.series.unit)}
            </td>
          </tr>
        </tbody>
      </table>
    </details>
    """
  end

  attr :values, :list, required: true
  attr :label, :string, required: true

  defp trend_spark(assigns) do
    n = length(assigns.values)

    max = chart_max(assigns.values)

    assigns =
      assign(assigns,
        path: TrafficComponents.line_path(assigns.values, max, n),
        dots: isolated_points(assigns.values, max, n)
      )

    ~H"""
    <svg
      viewBox="0 0 1000 160"
      preserveAspectRatio="none"
      class="w-full h-6"
      role="img"
      aria-label={@label}
    >
      <path :if={@path} d={@path} class="tv-line-1" vector-effect="non-scaling-stroke" />
      <path :for={d <- @dots} d={d} class="tv-dot-1" vector-effect="non-scaling-stroke" />
    </svg>
    """
  end

  # The y-scale top: the "nice" number holding the largest reported value.
  defp chart_max(values) do
    values
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> 0 end)
    |> Kernel./(1)
    |> Float.ceil()
    |> trunc()
    |> TrafficComponents.nice_max()
  end

  # A day with a value but no reported neighbour has no line segment to show
  # it, so it is drawn as a dot: a zero-length path with a round cap, which
  # stays circular under preserveAspectRatio="none" (non-scaling stroke).
  @doc false
  def isolated_points(_values, _max, n) when n < 1, do: []

  def isolated_points(values, max, n) do
    arr = List.to_tuple(values)
    at = fn i -> if i >= 0 and i < n, do: elem(arr, i) end

    for i <- 0..(n - 1), v = at.(i), not is_nil(v), is_nil(at.(i - 1)), is_nil(at.(i + 1)) do
      x = if n == 1, do: 500.0, else: i / (n - 1) * 1000
      y = 160 - v / max * 158
      p = "#{fmt(x)},#{fmt(y)}"
      "M#{p} L#{p}"
    end
  end

  defp chart_hits(days, _lines) when length(days) < 2, do: []

  defp chart_hits(days, lines) do
    n = length(days)
    step = 1000 / (n - 1)

    days
    |> Enum.with_index()
    |> Enum.map(fn {day, i} ->
      cx = i * step

      values =
        Enum.map_join(lines, " · ", fn l ->
          "#{l.label} #{format_value(Enum.at(l.series.values, i), l.series.unit)}"
        end)

      %{
        x: fmt(max(cx - step / 2, 0)),
        w: fmt(step),
        cx: fmt(cx),
        title: "#{Calendar.strftime(day, "%b %d")} — #{values}"
      }
    end)
  end

  defp reported?(lines, i), do: Enum.any?(lines, &(Enum.at(&1.series.values, i) != nil))

  defp day_label(nil), do: ""
  defp day_label(%Date{} = d), do: Calendar.strftime(d, "%b %d")

  defp slugify(title), do: title |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")

  defp fmt(f) when is_float(f), do: :erlang.float_to_binary(f, decimals: 1)
  defp fmt(i) when is_integer(i), do: Integer.to_string(i)

  attr :title, :string, default: nil
  attr :series, :list, required: true
  attr :replicas, :list, required: true
  attr :id, :string, required: true

  defp series_table(assigns) do
    ~H"""
    <div class={@title && "cyber-card p-4"} id={@id}>
      <h3 :if={@title} class="text-sm font-semibold mb-2">{@title}</h3>
      <div class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr>
              <th>Metric</th>
              <th>Labels</th>
              <th>Kind</th>
              <th :for={r <- @replicas} class="text-right font-mono">{r}</th>
              <th class="text-right">Updated (UTC)</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={s <- @series}>
              <td class="font-mono">{s.name}</td>
              <td class="font-mono text-base-content/70">{s.labels_key}</td>
              <td class="text-base-content/60">{s.kind}</td>
              <td :for={r <- @replicas} class="text-right font-mono">
                {format_value(Map.get(s.values, r), s.unit)}
              </td>
              <td class="text-right font-mono text-base-content/50">
                {Calendar.strftime(s.updated, "%H:%M")}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  # One entry per series (name + labels), values keyed by replica.
  defp group(rows) do
    rows
    |> Enum.group_by(&{&1.name, &1.labels_key})
    |> Enum.map(fn {{name, labels_key}, rs} ->
      first = hd(rs)

      %{
        name: name,
        labels_key: labels_key,
        kind: first.kind,
        unit: first.unit,
        values: Map.new(rs, &{replica(&1), &1.value}),
        updated: rs |> Enum.map(& &1.bucket) |> Enum.max(DateTime)
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.labels_key})
  end

  defp library_series?(%{name: "beam_" <> _}), do: true
  defp library_series?(%{name: "opscenter_" <> _}), do: true
  defp library_series?(_), do: false

  defp replica(%{server: server, placement: ""}), do: server
  defp replica(%{server: server, placement: placement}), do: "#{server}/#{placement}"

  defp format_value(nil, _unit), do: "—"

  defp format_value(v, "bytes") when is_number(v) and v >= 1_048_576, do: "#{Float.round(v / 1_048_576, 1)} MiB"

  defp format_value(v, "cents") when is_number(v), do: :erlang.float_to_binary(v / 100, decimals: 2)

  defp format_value(v, unit) when is_float(v) do
    text =
      if v == Float.round(v),
        do: Integer.to_string(trunc(v)),
        else: Float.to_string(Float.round(v, 3))

    if unit && unit not in ["count"], do: "#{text} #{unit}", else: text
  end

  defp format_value(v, _unit), do: to_string(v)
end

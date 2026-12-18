defmodule OpsCenterWeb.TrafficComponents do
  @moduledoc """
  B-3240 / B-3241: the traffic views — the Mission Control strip and the
  per-project TRAFFIC tab — drawn from `OpsCenter.Traffic`'s rollups.

  Server-rendered SVG, no charting library and no JavaScript: the CSP has no
  `'unsafe-eval'` (Vega draws nothing under it, 2026-09-17), and none is
  needed. Hover is CSS-only: every time bucket is an invisible hit target
  carrying an SVG `<title>` (the native tooltip, listing every series at that
  time) and a hairline that `:hover` reveals as the crosshair. Every value a
  tooltip shows is also in the table view, so hover never gates anything.

  Colours are the dataviz reference categorical slots 1–3 (blue, orange,
  aqua), validated against both themes' surfaces on 2026-11-29 — CVD ΔE ≥ 12.6
  in light and dark. Light-mode orange/aqua sit under 3:1 contrast, which is
  why the stacked chart always ships a valued legend and a table. The CSS
  classes (`.tv-*`) live in assets/css/app.css with a value set per theme.
  """

  use Phoenix.Component
  use OpsCenterWeb, :verified_routes

  # ── Mission Control strip (B-3240) ──────────────────────────────────────────

  attr :overview, :map, required: true
  attr :names, :map, default: %{}, doc: "slug => display name"

  def fleet_traffic(assigns) do
    assigns =
      assign(assigns,
        fleet: fleet_tile(assigns.overview),
        partial_count: length(assigns.overview.partial)
      )

    ~H"""
    <section class="mb-6" id="fleet-traffic">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-base font-bold tracking-wider uppercase text-primary glow-cyan">Traffic</h2>
        <span class="text-xs text-base-content/40 tracking-wider">
          human requests at the edge · last 24 h · 5-min buckets
        </span>
        <span class="flex-1 h-px bg-primary/10"></span>
        <span :if={@overview.expected > 0} class="text-xs font-mono text-base-content/40">
          {@overview.collected}/{@overview.expected} buckets collected<span :if={@partial_count > 0}>
            · {@partial_count} partial
          </span>
        </span>
      </div>

      <div
        :if={@overview.projects == []}
        class="cyber-card p-4 text-xs text-base-content/50 italic"
        id="fleet-traffic-empty"
      >
        No traffic collected yet. The rollup reads the HAProxy access log every 5 minutes; the first
        numbers appear after its next pass.
      </div>

      <div
        :if={@overview.projects != []}
        class="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-5 gap-2 traffic-viz"
      >
        <div class="cyber-card p-3 flex flex-col gap-1" id="traffic-tile-fleet">
          <.tile_body label="All projects" tile={@fleet} />
        </div>
        <%= for p <- @overview.projects do %>
          <%!-- Only a real project gets a link: a slug with no mission page
               (e.g. "unattributed") must not lead to a dead route. --%>
          <.link
            :if={Map.has_key?(@names, p.slug)}
            navigate={~p"/missions/#{p.slug}?tab=traffic"}
            class="cyber-card p-3 flex flex-col gap-1 hover:border-primary/60 transition-colors"
            id={"traffic-tile-#{p.slug}"}
          >
            <.tile_body label={Map.fetch!(@names, p.slug)} tile={project_tile(p)} />
          </.link>
          <div
            :if={!Map.has_key?(@names, p.slug)}
            class="cyber-card p-3 flex flex-col gap-1"
            id={"traffic-tile-#{p.slug}"}
          >
            <.tile_body label={"#{p.slug} (no project)"} tile={project_tile(p)} />
          </div>
        <% end %>
      </div>
    </section>
    """
  end

  attr :label, :string, required: true
  attr :tile, :map, required: true

  defp tile_body(assigns) do
    ~H"""
    <div class="flex items-baseline gap-2 min-w-0">
      <span class="text-xs text-base-content/60 truncate">{@label}</span>
      <span
        :if={@tile.error_share >= 0.01}
        class="ml-auto shrink-0 text-xs text-error font-mono"
        title="share of requests answered 5xx in the last hour"
      >
        ⚠ 5xx {format_pct(@tile.error_share)}
      </span>
    </div>
    <div class="flex items-baseline gap-2">
      <span class="text-lg font-semibold font-mono">{compact(@tile.last_hour)}</span>
      <span class="text-xs text-base-content/50">/ last hour</span>
    </div>
    <div class="text-xs text-base-content/50 font-mono">{delta_text(@tile)}</div>
    <.sparkline points={@tile.hourly} label={"#{@label}: human requests per hour, last 24 h"} />
    """
  end

  defp project_tile(p) do
    Map.put(p, :hourly, hourly(p.series))
  end

  defp fleet_tile(%{projects: projects}) do
    series =
      case projects do
        [] -> []
        ps -> ps |> Enum.map(& &1.series) |> Enum.zip_with(&Enum.sum/1)
      end

    last_hour = Enum.sum_by(projects, & &1.last_hour)
    # Each project's share is weighted by its own last-hour volume.
    errors = Enum.sum_by(projects, &(&1.error_share * &1.last_hour))

    %{
      last_hour: last_hour,
      same_hour_yesterday: Enum.sum_by(projects, & &1.same_hour_yesterday),
      error_share: if(last_hour > 0, do: errors / last_hour, else: 0.0),
      hourly: hourly(series)
    }
  end

  # 288 five-minute buckets → 24 hourly sums (the stat-tile sparkline contract
  # wants a dozen-odd points, not 288).
  defp hourly(series), do: series |> Enum.chunk_every(12) |> Enum.map(&Enum.sum/1)

  defp delta_text(%{same_hour_yesterday: 0, last_hour: 0}), do: "no traffic this hour or yesterday"

  defp delta_text(%{same_hour_yesterday: 0}), do: "none this hour yesterday"

  defp delta_text(%{last_hour: now, same_hour_yesterday: then}) do
    pct = (now - then) / then * 100
    sign = if pct >= 0, do: "+", else: "−"
    "#{sign}#{abs(round(pct))}% vs same hour yesterday"
  end

  attr :points, :list, required: true
  attr :label, :string, required: true

  defp sparkline(assigns) do
    assigns = assign(assigns, geometry: sparkline_geometry(assigns.points))

    ~H"""
    <svg
      viewBox="0 0 100 24"
      preserveAspectRatio="none"
      class="w-full h-6 mt-1"
      role="img"
      aria-label={@label}
    >
      <path :if={@geometry} d={@geometry.area} class="tv-fill-1" />
      <path :if={@geometry} d={@geometry.line} class="tv-line-1" vector-effect="non-scaling-stroke" />
    </svg>
    """
  end

  defp sparkline_geometry([]), do: nil
  defp sparkline_geometry([_]), do: nil

  defp sparkline_geometry(points) do
    max = max(Enum.max(points), 1)
    n = length(points) - 1

    coords =
      points
      |> Enum.with_index()
      |> Enum.map(fn {v, i} -> {fmt(i / n * 100), fmt(23 - v / max * 21)} end)

    line = "M" <> Enum.map_join(coords, " L", fn {x, y} -> "#{x},#{y}" end)
    %{line: line, area: line <> " L100,24 L0,24 Z"}
  end

  # ── Per-project TRAFFIC tab (B-3241) ────────────────────────────────────────

  attr :report, :map, default: nil
  attr :project, :map, required: true
  attr :error, :string, default: nil

  def traffic_panel(assigns) do
    ~H"""
    <div class="space-y-4 traffic-viz" id="traffic-panel">
      <div class="flex flex-wrap items-center gap-2">
        <span class="text-xs text-base-content/50 uppercase tracking-wider">Range</span>
        <button
          :for={r <- OpsCenter.Traffic.ranges()}
          phx-click="traffic_range"
          phx-value-range={r}
          class={[
            "btn btn-xs",
            if(@report && @report.range == r, do: "btn-primary", else: "btn-ghost")
          ]}
        >
          {r}
        </button>
        <span class="ml-auto text-xs text-base-content/40">
          {audience_label(@project)} · measured at the edge (HAProxy)
        </span>
      </div>

      <div :if={@error} class="cyber-card p-4 text-sm text-error">{@error}</div>
      <div
        :if={is_nil(@report) and is_nil(@error)}
        class="cyber-card p-4 text-xs text-base-content/50"
      >
        Loading traffic…
      </div>

      <div :if={@report}>
        <.summary_tiles report={@report} />

        <p :if={@report.partial != []} class="text-xs text-warning mt-2" id="traffic-partial-note">
          ⚠ {length(@report.partial)} bucket(s) in this range were collected partially (a log host did not
          answer, or a window was truncated) — their numbers are a lower bound.
        </p>

        <div class="cyber-card p-4 mt-4">
          <.stacked_chart report={@report} />
        </div>

        <div class="cyber-card p-4 mt-4">
          <.latency_chart report={@report} />
        </div>

        <div class="grid gap-4 mt-4 lg:grid-cols-2">
          <.routes_table report={@report} />
          <%= if @report.audience == :public do %>
            <.key_table
              title="Referring sites"
              empty="No referrers yet (measured from the B-3235 header capture on)."
              rows={@report.referrers}
              key_label="Site"
            />
            <.key_table
              title="Countries"
              empty="No country data yet (Cloudflare's CF-IPCountry)."
              rows={@report.countries}
              key_label="Country"
            />
          <% end %>
          <.key_table
            title="Served by"
            empty="No data."
            rows={@report.slots}
            key_label="HAProxy slot"
          />
        </div>

        <p class="text-xs text-base-content/40 mt-4 mb-2">
          Edge numbers count HTTP requests, not page views: after the first load a LiveView page navigates
          over one websocket (counted as “LiveView”). Bots, visitors, referrers and countries are measured
          from the header-capture rollout on. Hourly and daily latency is the request-weighted mean of the
          finer grain's percentiles. Visitors are distinct per bucket (daily-rotating hash, no IPs kept).
        </p>
      </div>
    </div>
    """
  end

  attr :report, :map, required: true

  defp summary_tiles(assigns) do
    s = assigns.report.summary
    counted = s.human + s.bot + s.live

    assigns =
      assign(assigns,
        tiles:
          [
            {"Human requests", compact(s.human), nil},
            {"Bot share", if(counted > 0, do: format_pct(s.bot / counted), else: "—"), "of non-excluded requests"},
            {"LiveView connections", compact(s.live), "websocket + long-poll"},
            {"5xx rate", if(s.requests > 0, do: format_pct(s.s5xx / s.requests), else: "—"), "#{compact(s.s5xx)} errors"},
            {"p95 latency", if(s.p95_ms, do: "#{s.p95_ms} ms", else: "—"), "human requests"}
          ] ++
            if(assigns.report.audience == :public,
              do: [
                {"Peak visitors", compact(s.peak_uniques), "distinct in one #{grain_word(assigns.report.grain)}"}
              ],
              else: [{"Time served", duration(s.time_ms), "summed request time"}]
            )
      )

    ~H"""
    <div class="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-6 gap-2">
      <div :for={{label, value, note} <- @tiles} class="cyber-card p-3">
        <div class="text-xs text-base-content/60">{label}</div>
        <div class="text-lg font-semibold font-mono">{value}</div>
        <div :if={note} class="text-xs text-base-content/40">{note}</div>
      </div>
    </div>
    """
  end

  @layers [human: "Human", bot: "Bots", live: "LiveView"]

  attr :report, :map, required: true

  defp stacked_chart(assigns) do
    series = assigns.report.series
    totals = Enum.map(series, &(&1.human + &1.bot + &1.live))
    max = totals |> Enum.max(fn -> 0 end) |> nice_max()
    n = length(series)

    layers =
      @layers
      |> Enum.with_index(1)
      |> Enum.reduce({[], List.duplicate(0, n)}, fn {{field, label}, slot}, {acc, base} ->
        values = Enum.map(series, &Map.fetch!(&1, field))
        top = Enum.zip_with(base, values, &(&1 + &2))

        {[
           %{
             slot: slot,
             label: label,
             field: field,
             total: Enum.sum(values),
             paths: band_paths(base, top, max, n)
           }
           | acc
         ], top}
      end)
      |> elem(0)
      |> Enum.reverse()

    assigns =
      assign(assigns,
        layers: layers,
        max: max,
        hits:
          hits(series, n, fn p ->
            "#{bucket_label(p.bucket, assigns.report.grain)} — human #{p.human} · bots #{p.bot} · LiveView #{p.live} · 5xx #{p.s5xx}"
          end)
      )

    ~H"""
    <div class="flex items-center gap-3 mb-2 flex-wrap">
      <h3 class="text-sm font-semibold">Requests per {grain_word(@report.grain)}</h3>
      <span :for={l <- @layers} class="flex items-center gap-1 text-xs text-base-content/70">
        <span class={"inline-block w-3 h-3 rounded-sm tv-swatch-#{l.slot}"}></span>
        {l.label} <span class="font-mono text-base-content/50">{compact(l.total)}</span>
      </span>
    </div>
    <.chart_frame max={@max} report={@report}>
      <%= for l <- @layers do %>
        <path :if={l.paths} d={l.paths.area} class={"tv-band-#{l.slot}"} />
        <path
          :if={l.paths}
          d={l.paths.edge}
          class={"tv-line-#{l.slot}"}
          vector-effect="non-scaling-stroke"
        />
      <% end %>
      <.hit_layer hits={@hits} />
    </.chart_frame>
    <.data_table report={@report} />
    """
  end

  attr :report, :map, required: true

  defp latency_chart(assigns) do
    series = assigns.report.series
    n = length(series)
    values = Enum.map(series, & &1.p95_ms)
    max = values |> Enum.reject(&is_nil/1) |> Enum.max(fn -> 0 end) |> nice_max()

    assigns =
      assign(assigns,
        max: max,
        line: line_path(values, max, n),
        hits:
          hits(series, n, fn p ->
            "#{bucket_label(p.bucket, assigns.report.grain)} — p95 #{if p.p95_ms, do: "#{p.p95_ms} ms", else: "no human requests"}"
          end)
      )

    ~H"""
    <div class="flex items-center gap-3 mb-2">
      <h3 class="text-sm font-semibold">p95 latency, human requests</h3>
      <span class="text-xs text-base-content/50">ms · total request time at HAProxy</span>
    </div>
    <.chart_frame max={@max} report={@report} unit=" ms">
      <path :if={@line} d={@line} class="tv-line-1" vector-effect="non-scaling-stroke" />
      <.hit_layer hits={@hits} />
    </.chart_frame>
    """
  end

  attr :max, :integer, required: true
  attr :report, :map, required: true
  attr :unit, :string, default: ""
  slot :inner_block, required: true

  defp chart_frame(assigns) do
    ~H"""
    <div class="flex gap-2">
      <div class="flex flex-col justify-between text-xs font-mono text-base-content/50 text-right w-12 shrink-0 h-40">
        <span>{compact(@max)}{@unit}</span>
        <span>{mid_tick(@max)}{@unit}</span>
        <span>0</span>
      </div>
      <div class="flex-1 min-w-0">
        <svg viewBox="0 0 1000 160" preserveAspectRatio="none" class="w-full h-40 block" role="img">
          <line
            :for={y <- [0, 80, 159]}
            x1="0"
            x2="1000"
            y1={y}
            y2={y}
            class="tv-grid"
            vector-effect="non-scaling-stroke"
          />
          {render_slot(@inner_block)}
        </svg>
        <div class="flex justify-between text-xs font-mono text-base-content/50 mt-1">
          <span>{bucket_label(@report.from, @report.grain)}</span>
          <span>{bucket_label(@report.to, @report.grain)} UTC</span>
        </div>
      </div>
    </div>
    """
  end

  attr :hits, :list, required: true

  defp hit_layer(assigns) do
    ~H"""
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
    """
  end

  attr :report, :map, required: true

  defp data_table(assigns) do
    ~H"""
    <details class="mt-3 text-xs" id="traffic-data-table">
      <summary class="cursor-pointer text-base-content/50">table view</summary>
      <div class="max-h-64 overflow-y-auto mt-2">
        <table class="table table-xs">
          <thead>
            <tr>
              <th>Bucket (UTC)</th>
              <th class="text-right">Human</th>
              <th class="text-right">Bots</th>
              <th class="text-right">LiveView</th>
              <th class="text-right">5xx</th>
              <th class="text-right">p95 ms</th>
              <th class="text-right">Visitors</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={p <- Enum.reverse(@report.series)} :if={p.human + p.bot + p.live + p.s5xx > 0}>
              <td class="font-mono">{bucket_label(p.bucket, @report.grain)}</td>
              <td class="text-right font-mono">{p.human}</td>
              <td class="text-right font-mono">{p.bot}</td>
              <td class="text-right font-mono">{p.live}</td>
              <td class="text-right font-mono">{p.s5xx}</td>
              <td class="text-right font-mono">{p.p95_ms || "—"}</td>
              <td class="text-right font-mono">{p.uniques || "—"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </details>
    """
  end

  attr :report, :map, required: true

  defp routes_table(assigns) do
    rows = assigns.report.routes
    total_time = max(Enum.sum_by(rows, & &1.time_ms), 1)
    total_requests = max(Enum.sum_by(rows, & &1.requests), 1)

    assigns =
      assign(assigns,
        rows: rows,
        internal?: assigns.report.audience == :internal,
        total_time: total_time,
        total_requests: total_requests
      )

    ~H"""
    <div class="cyber-card p-4" id="traffic-routes">
      <h3 class="text-sm font-semibold mb-1">
        {if @internal?, do: "Where the time goes", else: "Top routes"}
      </h3>
      <p class="text-xs text-base-content/50 mb-2">
        {if @internal?,
          do: "Routes ranked by summed request time — the ones worth optimising first.",
          else: "Human requests by route (ids collapsed)."}
      </p>
      <p :if={@rows == []} class="text-xs text-base-content/40 italic">
        No human requests in this range.
      </p>
      <table :if={@rows != []} class="table table-xs">
        <thead>
          <tr>
            <th>Route</th>
            <th class="text-right">Requests</th>
            <th class="text-right">{if @internal?, do: "Time share", else: "Share"}</th>
            <th class="text-right">p95</th>
            <th class="text-right">5xx</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={r <- @rows}>
            <td class="font-mono truncate max-w-64" title={r.key}>{r.key}</td>
            <td class="text-right font-mono">{compact(r.requests)}</td>
            <td class="text-right font-mono">
              {if @internal?,
                do: format_pct(r.time_ms / @total_time),
                else: format_pct(r.requests / @total_requests)}
            </td>
            <td class="text-right font-mono">{if r.p95_ms, do: "#{r.p95_ms} ms", else: "—"}</td>
            <td class={["text-right font-mono", r.s5xx > 0 && "text-error"]}>{r.s5xx}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :empty, :string, required: true
  attr :rows, :list, required: true
  attr :key_label, :string, required: true

  defp key_table(assigns) do
    assigns = assign(assigns, total: max(Enum.sum_by(assigns.rows, & &1.requests), 1))

    ~H"""
    <div class="cyber-card p-4">
      <h3 class="text-sm font-semibold mb-2">{@title}</h3>
      <p :if={@rows == []} class="text-xs text-base-content/40 italic">{@empty}</p>
      <table :if={@rows != []} class="table table-xs">
        <thead>
          <tr>
            <th>{@key_label}</th>
            <th class="text-right">Requests</th>
            <th class="text-right">Share</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={r <- @rows}>
            <td class="font-mono truncate max-w-64" title={r.key}>{r.key}</td>
            <td class="text-right font-mono">{compact(r.requests)}</td>
            <td class="text-right font-mono">{format_pct(r.requests / @total)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # ── geometry ───────────────────────────────────────────────────────────────

  # One stacked band between `base` and `top` (both per-bucket cumulative
  # counts), in the 1000×160 chart space. `edge` is the band's top line.
  @doc false
  def band_paths(_base, _top, _max, n) when n < 2, do: nil

  def band_paths(base, top, max, n) do
    xs = for i <- 0..(n - 1), do: fmt(i / (n - 1) * 1000)
    ys = fn values -> Enum.map(values, &fmt(160 - &1 / max * 158)) end
    top_pts = Enum.zip(xs, ys.(top))
    base_pts = xs |> Enum.zip(ys.(base)) |> Enum.reverse()

    edge = "M" <> Enum.map_join(top_pts, " L", fn {x, y} -> "#{x},#{y}" end)

    %{
      edge: edge,
      area: edge <> " L" <> Enum.map_join(base_pts, " L", fn {x, y} -> "#{x},#{y}" end) <> " Z"
    }
  end

  # A line that breaks over buckets with no value (nil) instead of drawing 0.
  @doc false
  def line_path(_values, _max, n) when n < 2, do: nil

  def line_path(values, max, n) do
    values
    |> Enum.with_index()
    |> Enum.reduce({[], :pen_up}, fn
      {nil, _i}, {acc, _} ->
        {acc, :pen_up}

      {v, i}, {acc, pen} ->
        cmd = if pen == :pen_up, do: "M", else: "L"
        {["#{cmd}#{fmt(i / (n - 1) * 1000)},#{fmt(160 - v / max * 158)}" | acc], :pen_down}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> case do
      [] -> nil
      cmds -> Enum.join(cmds, " ")
    end
  end

  defp hits(_series, n, _title) when n < 2, do: []

  defp hits(series, n, title_fun) do
    step = 1000 / (n - 1)

    series
    |> Enum.with_index()
    |> Enum.map(fn {p, i} ->
      cx = i * step
      %{x: fmt(max(cx - step / 2, 0)), w: fmt(step), cx: fmt(cx), title: title_fun.(p)}
    end)
  end

  # The y-scale top: the smallest "nice" number (10, 12, 15, 20, 25, 30, 40, 50,
  # 60, 80, 100 × 10^k) that holds `max`, so the top and middle ticks are clean
  # (250/125, 400/200, 6K/3K) without wasting much height, and the scale the
  # marks are drawn on is the one the labels state.
  @doc false
  def nice_max(max) when max <= 2, do: 2

  def nice_max(max) do
    mag = Integer.pow(10, max(floor(:math.log10(max)) - 1, 0))

    Enum.find_value(
      [10, 12, 15, 20, 25, 30, 40, 50, 60, 80, 100],
      &if(&1 * mag >= max, do: &1 * mag)
    )
  end

  defp mid_tick(max) when rem(max, 2) == 0, do: compact(div(max, 2))
  defp mid_tick(max), do: :erlang.float_to_binary(max / 2, decimals: 1)

  defp fmt(f) when is_float(f), do: :erlang.float_to_binary(f, decimals: 1)
  defp fmt(i) when is_integer(i), do: Integer.to_string(i)

  # ── formatting ─────────────────────────────────────────────────────────────

  @doc false
  def compact(nil), do: "—"
  def compact(n) when is_float(n), do: compact(round(n))
  def compact(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  def compact(n) when n >= 10_000, do: "#{Float.round(n / 1_000, 1)}K"

  def compact(n) when n >= 1_000 do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def compact(n), do: Integer.to_string(n)

  defp format_pct(f) when f >= 0.1, do: "#{round(f * 100)}%"
  # A real but tiny share must not print as "0.0%" next to a non-zero count.
  defp format_pct(f) when f > 0 and f < 0.001, do: "<0.1%"
  defp format_pct(f), do: "#{Float.round(f * 100, 1)}%"

  defp duration(ms) when ms >= 3_600_000, do: "#{Float.round(ms / 3_600_000, 1)} h"
  defp duration(ms) when ms >= 60_000, do: "#{Float.round(ms / 60_000, 1)} min"
  defp duration(ms), do: "#{Float.round(ms / 1_000, 1)} s"

  defp grain_word(:five_min), do: "5 min"
  defp grain_word(:hourly), do: "hour"
  defp grain_word(:daily), do: "day"

  defp bucket_label(%DateTime{} = t, :five_min), do: Calendar.strftime(t, "%b %d %H:%M")
  defp bucket_label(%DateTime{} = t, :hourly), do: Calendar.strftime(t, "%b %d %H:00")
  defp bucket_label(%DateTime{} = t, :daily), do: Calendar.strftime(t, "%b %d")

  defp audience_label(%{audience: :internal}), do: "internal project — optimisation view"
  defp audience_label(_), do: "public project — visitor view"
end

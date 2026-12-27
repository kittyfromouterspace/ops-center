defmodule OpsCenterWeb.BoardComponents do
  @moduledoc """
  The situation board's building blocks (B-5404), shared by Mission Control
  (counts and the top situations), Alerts › Situations (every situation,
  the agent's agreement with you, the verdict form) and Activity (changes,
  automation).
  """
  use OpsCenterWeb, :html

  # B-5404: verdicts in words. The stored values stay as they are.
  @verdicts [
    {"true_positive", "Real problem"},
    {"noise", "Noise"},
    {"duplicate", "Duplicate"},
    {"known", "Known issue"},
    {"benign_change", "Expected change"}
  ]

  @doc "The verdict values and their labels, in order."
  def verdicts, do: @verdicts

  @doc ~s(A verdict in words, e.g. `"true_positive"` → `"Real problem"`.)
  def verdict_label(value) do
    Enum.find_value(@verdicts, to_string(value), fn {v, label} ->
      if v == to_string(value), do: label
    end)
  end

  attr :situation, :map, required: true
  attr :can_label, :boolean, default: false

  @doc "One situation in full: why, missions, verdicts, evidence and (admins) the verdict form."
  def situation_card(assigns) do
    ~H"""
    <div class="cyber-card p-3 flex flex-col gap-1" id={"situation-#{@situation.id}"}>
      <div class="flex items-center gap-2 min-w-0">
        <span class={"badge badge-sm font-mono " <> band_class(@situation.band)}>{@situation.band} · {@situation.score}</span>
        <span class="text-sm font-medium truncate">{@situation.title}</span>
        <span class={"badge badge-xs ml-auto shrink-0 " <> ownership_class(@situation.ownership)}>{@situation.ownership}</span>
      </div>
      <div class="text-xs text-base-content/60 flex flex-wrap gap-x-3">
        <span :for={line <- Enum.take(@situation.why, 2)}>{line}</span>
      </div>
      <div class="text-xs text-base-content/50 flex flex-wrap gap-x-3">
        <span :if={@situation.projects != []} class="font-mono">{Enum.join(@situation.projects, " · ")}</span>
        <span :if={@situation.shadow_verdict} title={@situation.shadow_note || ""}>Agent: {verdict_label(
          @situation.shadow_verdict
        )}</span>
        <span :if={@situation.disposition} class="text-success" id={"owner-label-#{@situation.id}"}>You: {verdict_label(
          @situation.disposition
        )}</span>
      </div>
      <%!-- B-5404: the verdict in words, recorded after a confirm step --%>
      <.form
        :if={@can_label}
        for={%{}}
        id={"verdict-#{@situation.id}"}
        phx-submit="label"
        class="flex flex-wrap items-center gap-2 text-xs"
      >
        <input type="hidden" name="situation_id" value={@situation.id} />
        <select name="verdict" class="select select-xs select-bordered" aria-label="Verdict">
          <option
            :for={{value, label} <- verdicts()}
            value={value}
            selected={@situation.disposition == value}
          >
            {label}
          </option>
        </select>
        <input
          type="text"
          name="note"
          placeholder="Note (optional)"
          aria-label="Note"
          class="input input-xs input-bordered w-48"
        />
        <.button
          type="submit"
          size="xs"
          variant="secondary"
          confirm="Record this verdict for the situation?"
        >
          Record verdict
        </.button>
      </.form>
      <details class="text-xs text-base-content/60" id={"evidence-#{@situation.id}"}>
        <summary class="cursor-pointer text-base-content/40">evidence</summary>
        <ul class="list-disc list-inside mt-1">
          <li :for={line <- @situation.why}>{line}</li>
        </ul>
        <div class="mt-1 font-mono">
          <span
            :for={f <- @situation.factors}
            :if={f["contribution"] > 0 or Map.has_key?(f, "floor") or f["name"] == "ownership"}
            class="mr-3"
          >
            {f["name"]}={f["value"]}{if f["floor"], do: " (floor #{f["floor"]})"}{if f["state"],
              do: " (#{f["state"]})"}
          </span>
        </div>
        <div :if={@situation.ownership_evidence != %{}} class="mt-1">
          <span :for={c <- @situation.ownership_evidence["claims"] || []} class="mr-3">claim {c[
            "phase"
          ]} job={c[
            "job"
          ]}</span>
          <span :for={p <- @situation.ownership_evidence["proposals"] || []} class="mr-3">proposal {p[
            "status"
          ]}</span>
          <.link
            :for={n <- @situation.ownership_evidence["findings"] || []}
            navigate={"/backlog/#{n}"}
            class="link link-hover mr-3"
          >{n}</.link>
          <span :if={(@situation.ownership_evidence["uncovered"] || []) != []}>uncovered: {Enum.join(
            @situation.ownership_evidence["uncovered"],
            ", "
          )}</span>
        </div>
        <div class="mt-1 font-mono text-base-content/40">{@situation.key}</div>
      </details>
    </div>
    """
  end

  attr :agreement, :map, required: true

  @doc "B-2620: does the agent's shadow verdict agree with yours?"
  def agreement(assigns) do
    ~H"""
    <div class="cyber-card p-3 mb-6 text-xs" id="agreement">
      <span class="font-bold">Agent verdict vs yours (14 days):</span>
      <span :if={@agreement.pairs == 0} class="text-base-content/50">
        no situation has both verdicts yet ({@agreement.owner_labels} labelled by you)
      </span>
      <span :if={@agreement.pairs > 0}>
        {@agreement.agree} of {@agreement.pairs} agree ({round((@agreement.rate || 0) * 100)}%)
      </span>
      <div :for={d <- @agreement.disagreements} class="text-base-content/60">
        <a href={"#situation-#{d.situation_id}"} class="link link-hover">{d.title}</a>
        · agent: {verdict_label(d.sage)}, you: {verdict_label(d.owner)}{if d.owner_note,
          do: " (#{d.owner_note})"}
      </div>
    </div>
    """
  end

  attr :automation, :map, required: true

  @doc "B-2495 (b): is the automation keeping up?"
  def automation(assigns) do
    ~H"""
    <.band
      title="Automation at work"
      subtitle="claims, builds, swaps, proposal outcomes (7d)"
      tone={if @automation.claims.stalled > 0, do: "warning", else: "info"}
    >
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="automation">
        <.alert_card
          title="Alert claims"
          count={@automation.claims.total}
          tone={if @automation.claims.stalled > 0, do: "warning", else: "info"}
          empty="No live claims"
        >
          <:row :if={@automation.claims.total > 0}>
            <span class="text-xs font-mono text-base-content/60">
              {@automation.claims.by_phase
              |> Enum.sort()
              |> Enum.map_join(" · ", fn {p, n} -> "#{p} #{n}" end)}{if @automation.claims.stalled > 0,
                do: " · #{@automation.claims.stalled} STALLED"}
            </span>
          </:row>
          <:row :for={c <- @automation.claims.rows}>
            <span class={"badge badge-xs mr-2 " <> ownership_class(c.state)}>{c.phase}</span>
            <span class="font-mono text-xs">{c.project}/{c.category}</span>
            <span class="text-xs text-base-content/50 ml-2">{c.claimant}</span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Proposal outcomes (7d)"
          count={@automation.proposals_7d.total}
          tone={
            if @automation.proposals_7d.failed_refused + @automation.proposals_7d.failed_error > 0,
              do: "warning",
              else: "info"
          }
          empty="No proposals in 7 days"
        >
          <:row :if={@automation.proposals_7d.total > 0}>
            <span id="proposal-outcomes" class="text-xs font-mono">
              executed {@automation.proposals_7d.executed} · refused {@automation.proposals_7d.failed_refused} · error {@automation.proposals_7d.failed_error} · target gone {@automation.proposals_7d.failed_stale_target} · awaiting {@automation.proposals_7d.awaiting} · rejected {@automation.proposals_7d.rejected}
            </span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Builds in progress"
          count={length(@automation.builds)}
          tone="info"
          empty="No builds running"
        >
          <:row :for={b <- @automation.builds}>
            <span class="font-mono text-xs">{b.project}</span>
            <span class="text-xs text-base-content/50 ml-2">
              {b.status}{if b[:step], do: " · #{b.step}"} · {b.source_ref}
            </span>
          </:row>
        </.alert_card>
        <.alert_card
          title="Swaps in progress"
          count={length(@automation.swaps)}
          tone="info"
          empty="No swaps in flight"
        >
          <:row :for={s <- @automation.swaps}>
            <span class="font-mono text-xs">{s.project}/{s.placement}</span>
            <span class="text-xs text-base-content/50 ml-2">{s.server} · {s.phase} → {s.target_version}</span>
          </:row>
        </.alert_card>
      </div>
    </.band>
    """
  end

  attr :changes, :map, required: true

  @doc "B-2495 (b): what changed in the last 24 hours."
  def changes(assigns) do
    ~H"""
    <.band
      title="What changed (24h)"
      subtitle="deploys, builds, config / secret / binding writes"
      tone={if @changes.failed_builds != [], do: "warning", else: "info"}
    >
      <div class="cyber-card p-3 text-xs" id="changes">
        <div :if={@changes.linked_situations != []} class="mb-2 text-warning">
          Linked to a change:
          <a
            :for={s <- @changes.linked_situations}
            href={"/alerts?tab=situations#situation-#{s.id}"}
            class="link link-hover mr-3"
          >{s.band} {s.title}</a>
        </div>
        <div :for={b <- @changes.failed_builds} class="text-error mb-1">
          build FAILED · <span class="font-mono">{b.project} {b.source_ref}</span>
          <span class="text-base-content/50 ml-2">{b.error}</span>
        </div>
        <div :if={@changes.rows == []} class="italic text-base-content/40">
          No changes in 24 hours
        </div>
        <div :for={r <- @changes.rows} class="flex gap-2 min-w-0">
          <.time at={r.at} format={:relative} class="font-mono text-base-content/40 shrink-0" />
          <.status_badge status={:none} label={r.change} />
          <span class="font-mono shrink-0">{r.project}{if r.server, do: "@#{r.server}"}</span>
          <span class="truncate text-base-content/60">{r.summary}</span>
        </div>
        <div :if={@changes.total > length(@changes.rows)} class="mt-1 text-base-content/40">
          +{@changes.total - length(@changes.rows)} more
        </div>
      </div>
    </.band>
    """
  end

  def band_class("P1"), do: "badge-error"
  def band_class("P2"), do: "badge-warning"
  def band_class("P3"), do: "badge-info"
  def band_class(_), do: "badge-ghost"

  def ownership_class("unowned"), do: "badge-outline"
  def ownership_class("stalled"), do: "badge-error"
  def ownership_class("needs_human"), do: "badge-warning"
  def ownership_class(o) when o in ["in_flight", "partial"], do: "badge-info"
  def ownership_class(_), do: "badge-ghost"

  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :tone, :string, default: "info"
  slot :inner_block, required: true

  def band(assigns) do
    ~H"""
    <section class="mb-8">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class={[
          "text-base font-bold tracking-wider uppercase",
          band_title_class(@tone)
        ]}>
          {@title}
        </h2>
        <span :if={@subtitle} class="text-xs text-base-content/40 tracking-wider">
          {@subtitle}
        </span>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  defp band_title_class("error"), do: "text-error glow-cyan"
  defp band_title_class("warning"), do: "text-warning"
  defp band_title_class(_), do: "text-primary glow-cyan"

  attr :title, :string, required: true
  attr :count, :integer, required: true
  attr :tone, :string, default: "info"
  attr :empty, :string, default: "No items"
  slot :row

  def alert_card(assigns) do
    ~H"""
    <div class={[
      "cyber-card p-4",
      @count > 0 && card_border(@tone)
    ]}>
      <div class="flex items-center justify-between mb-3">
        <h3 class="text-sm font-bold tracking-wider uppercase text-primary/90">{@title}</h3>
        <span class={"badge badge-sm font-mono " <> count_class(@tone, @count)}>{@count}</span>
      </div>
      <div :if={@count > 0 && @row != []} class="space-y-1.5">
        <div :for={row <- @row} class="text-xs">
          {render_slot(row)}
        </div>
      </div>
      <div :if={@count == 0} class="text-xs text-base-content/40 italic">
        {@empty}
      </div>
    </div>
    """
  end

  defp card_border("error"), do: "border-error/30"
  defp card_border("warning"), do: "border-warning/30"
  defp card_border(_), do: ""

  defp count_class(_, 0), do: "badge-success"
  defp count_class("error", _), do: "badge-error"
  defp count_class("warning", _), do: "badge-warning"
  defp count_class("success", _), do: "badge-success"
  defp count_class(_, _), do: "badge-info"
end

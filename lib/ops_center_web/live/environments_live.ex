defmodule OpsCenterWeb.EnvironmentsLive do
  @moduledoc """
  B-5261: a project's environments page, /missions/:slug/environments.

    * a test project without live: the **go-live** wizard;
    * a live (or untagged) project without test: **add a test environment**;
    * a linked pair: the **readiness checklist** of the other side.

  The wizard edits a `Plan` derived from this project, shows its problems and
  warnings as you type, and files it on /approvals (`GoLive.request/2`).
  Nothing is created until a person approves it. Fleet operators only.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Access
  alias OpsCenter.Environments
  alias OpsCenter.Environments.Checklist
  alias OpsCenter.Environments.GoLive
  alias OpsCenter.Environments.Plan
  alias OpsCenter.Environments.Promote
  alias OpsCenter.Environments.Refresh
  alias OpsCenter.Infrastructure.FirecrackerManager

  @impl true
  def mount(%{"slug" => slug}, _session, socket) do
    back = "/missions/#{slug}"

    if Access.fleet_operator?(socket.assigns.current_user) do
      case Environments.pair(slug) do
        {:ok, pair} ->
          {:ok,
           socket
           |> assign(slug: slug, back: back, page_title: "Environments · #{slug}")
           |> load(pair)}

        {:error, _} ->
          {:ok, socket |> put_flash(:error, "No mission #{slug}.") |> redirect(to: "/missions")}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, "Only fleet operators manage environments.")
       |> redirect(to: back)}
    end
  end

  # The mode follows the pair: what is missing is what the page offers.
  defp load(socket, pair) do
    current =
      pair.single ||
        if(pair.test && pair.test.slug == socket.assigns.slug, do: pair.test, else: pair.live)

    case {pair.test, pair.live} do
      {%{} = test, %{} = live} ->
        other = if current.id == test.id, do: live, else: test

        socket
        |> assign(live: live, test: test)
        |> load_promote()
        |> assign(
          mode: :pair,
          project: current,
          other: other,
          checklist: Checklist.for_project(other)
        )

      {%{} = test, nil} ->
        start_wizard(socket, :go_live, test)

      {nil, %{} = live} ->
        start_wizard(socket, :add_test, live)

      {nil, nil} ->
        start_wizard(socket, :go_live, current)
    end
  end

  # B-5262: what live can be promoted to, what it lacks, what is waiting.
  defp load_promote(socket) do
    live = socket.assigns.live

    socket
    |> load_refresh()
    |> assign(
      candidates: Promote.candidates(live),
      drift: Promote.drift(live),
      promote_pending: Promote.pending(live.slug)
    )
  end

  # B-5264: the button needs rules on live's build; the full coverage check
  # (it reads live's schema) runs when the request is filed.
  defp load_refresh(socket) do
    rules =
      case OpsCenter.Anonymise.running_rules(socket.assigns.live) do
        {:ok, r} -> {:ok, r}
        {:error, _reason, message} -> {:error, message}
      end

    assign(socket,
      refresh_rules: rules,
      refresh_pending: Refresh.pending(socket.assigns.test.slug)
    )
  end

  defp start_wizard(socket, kind, source) do
    bindings = GoLive.bindings(source.slug)

    socket
    |> assign(
      mode: kind,
      project: source,
      source_bindings: bindings,
      pending: GoLive.pending(source.slug)
    )
    |> assign(
      shared_choices: shared_choices(bindings, source.slug),
      servers: Enum.uniq((source.target_servers || []) ++ FirecrackerManager.configured_servers())
    )
    |> put_plan(derive(kind, source, bindings, []))
  end

  defp derive(:go_live, source, bindings, opts), do: Plan.go_live(source, bindings, opts)
  defp derive(:add_test, source, bindings, opts), do: Plan.add_test(source, bindings, opts)

  defp put_plan(socket, plan) do
    {problems, warnings} = GoLive.check(plan)
    assign(socket, plan: plan, problems: problems, warnings: warnings)
  end

  # Bindings to a service other than the project's own: the only ones live
  # may keep sharing.
  defp shared_choices(bindings, slug) do
    for b <- bindings,
        b.secret_service != slug,
        b.env_var_name not in Plan.platform_secrets(),
        do: b
  end

  @impl true
  def handle_event("change", %{"plan" => params}, socket), do: {:noreply, put_plan(socket, from_form(socket, params))}

  def handle_event("refresh", _params, socket) do
    case Refresh.request(socket.assigns.test, socket.assigns.current_user) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_refresh()
         |> put_flash(
           :info,
           "Filed for approval. Test's data changes once a person approves it on /approvals."
         )}

      {:error, message} ->
        {:noreply, socket |> load_refresh() |> put_flash(:error, message)}
    end
  end

  def handle_event("promote", %{"hash" => hash}, socket) do
    case Promote.request(socket.assigns.live, hash, socket.assigns.current_user) do
      {:ok, _proposal} ->
        {:noreply,
         socket
         |> load_promote()
         |> put_flash(
           :info,
           "Filed for approval. Live moves once a person approves it on /approvals."
         )}

      {:error, message} ->
        {:noreply, socket |> load_promote() |> put_flash(:error, message)}
    end
  end

  def handle_event("submit", %{"plan" => params}, socket) do
    plan = from_form(socket, params)

    case GoLive.request(plan, socket.assigns.current_user) do
      {:ok, proposal} ->
        {:noreply,
         socket
         |> assign(pending: proposal)
         |> put_plan(plan)
         |> put_flash(
           :info,
           "Filed for approval. Approve it on /approvals; nothing is created before that."
         )}

      {:error, message} ->
        {:noreply, socket |> put_plan(plan) |> put_flash(:error, message)}
    end
  end

  defp from_form(socket, params) do
    %{mode: kind, project: source, source_bindings: bindings} = socket.assigns

    opts = [
      slug: String.trim(params["slug"] || ""),
      name: String.trim(params["name"] || ""),
      domain: String.trim(params["domain"] || ""),
      domains: split(params["domains"]),
      target_servers: Enum.reject(params["target_servers"] || [], &(&1 == "")),
      memory_mb: int(params["memory_mb"], source.memory_mb),
      cpu_units: int(params["cpu_units"], source.cpu_units),
      keep_shared: Enum.reject(params["keep_shared"] || [], &(&1 == ""))
    ]

    derive(kind, source, bindings, opts)
  end

  defp split(nil), do: []

  defp split(text), do: text |> String.split([",", "\n", " "], trim: true) |> Enum.map(&String.trim/1)

  defp int(value, default) do
    case Integer.parse(to_string(value || "")) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-4xl p-6 font-mono text-sm">
      <.link navigate={@back} class="text-xs uppercase tracking-wider opacity-60 hover:opacity-100">
        ← {@slug}
      </.link>

      <div :if={@mode == :pair}>
        <h1 class="mt-3 mb-1 text-lg font-semibold uppercase tracking-wider">
          Readiness · {@other.slug}
        </h1>
        <p class="mb-4 opacity-70">
          {@project.slug} and {@other.slug} are linked. What {@other.slug} still needs:
        </p>
        <ul class="space-y-1">
          <li
            :for={item <- @checklist.items}
            data-check={check_id(item.id)}
            class={[
              "flex gap-3 rounded border px-3 py-2",
              (item.ok? && "border-success/30") || "border-warning/40"
            ]}
          >
            <span class={(item.ok? && "text-success") || "text-warning"}>{(item.ok? && "✓") || "○"}</span>
            <span class="w-56 shrink-0 font-semibold">{item.label}</span>
            <span class="opacity-80">{item.detail}</span>
          </li>
        </ul>
        <p :if={@checklist.complete?} class="mt-4 text-success">Everything is in place.</p>

        <section data-refresh class="mt-8">
          <h2 class="mb-1 text-base font-semibold uppercase tracking-wider">
            Refresh test from live
          </h2>
          <p class="mb-3 opacity-70">
            Replaces {@test.slug}'s data with {@live.slug}'s, anonymised by the rules in <code>.opscenter/anonymise.yml</code>. Refused unless every personal column has a rule. Waits for
            approval on <.link navigate="/approvals" class="underline">/approvals</.link>.
          </p>
          <div :if={@refresh_pending} class="mb-3 rounded border border-info/40 px-3 py-2">
            A refresh is {status_text(@refresh_pending.status)}.
          </div>
          <p :if={match?({:ok, _}, @refresh_rules)} class="mb-2 opacity-70">
            Rules of {@live.slug}'s build {String.slice(elem(@refresh_rules, 1).version, 0, 12)} (digest {elem(
              @refresh_rules,
              1
            ).digest}).
          </p>
          <p :if={match?({:error, _}, @refresh_rules)} class="mb-2 text-warning">
            {elem(@refresh_rules, 1)}
          </p>
          <button
            type="button"
            phx-click="refresh"
            disabled={!match?({:ok, _}, @refresh_rules)}
            class="btn btn-sm btn-warning"
          >
            Refresh test from live
          </button>
        </section>

        <h2 class="mt-8 mb-1 text-base font-semibold uppercase tracking-wider">
          Promote to {@live.slug}
        </h2>
        <p class="mb-3 opacity-70">
          Builds {@test.slug} ran healthily. Promoting an older one rolls live back. Each promote waits for
          approval on <.link navigate="/approvals" class="underline">/approvals</.link>.
        </p>

        <div
          :if={@promote_pending}
          data-promote-pending
          class="mb-3 rounded border border-info/40 px-3 py-2"
        >
          A promote is {status_text(@promote_pending.status)}: {@promote_pending.proposed_action}
        </div>

        <div
          :if={@drift.blocking? or @drift.config_missing != []}
          data-drift
          class="mb-3 rounded border border-warning/40 px-3 py-2"
        >
          <p :if={@drift.bindings_missing != []} class="text-warning">
            Secrets {@test.slug} has and {@live.slug} lacks: {Enum.join(@drift.bindings_missing, ", ")}
          </p>
          <p :if={@drift.bindings_inactive != []} class="text-warning">
            Secrets not active on {@live.slug}: {Enum.join(@drift.bindings_inactive, ", ")}
          </p>
          <p :if={@drift.config_missing != []} class="opacity-80">
            Config keys only on {@test.slug}: {Enum.join(@drift.config_missing, ", ")}
          </p>
          <p :if={@drift.blocking?} class="mt-1">Set the secrets on live before promoting.</p>
        </div>

        <p :if={@candidates == []} class="opacity-70">{@test.slug} has not run a build yet.</p>
        <ul class="space-y-1">
          <li
            :for={c <- @candidates}
            data-candidate={c.hash}
            class={[
              "flex items-center gap-3 rounded border px-3 py-2",
              (c.live? && "border-primary") || "border-base-content/10"
            ]}
          >
            <span class="w-28 shrink-0">{String.slice(c.hash, 0, 12)}</span>
            <span class="w-24 shrink-0 opacity-80">{c.release_tag ||
              String.slice(c.source_ref || "", 0, 8)}</span>
            <span class="opacity-60">ran {Calendar.strftime(c.converged_at, "%Y-%m-%d %H:%M")}</span>
            <span :if={c.live?} class="ml-auto text-primary">LIVE</span>
            <button
              :if={!c.live?}
              type="button"
              phx-click="promote"
              phx-value-hash={c.hash}
              disabled={@drift.blocking?}
              class="btn btn-xs btn-primary ml-auto"
            >
              Promote
            </button>
          </li>
        </ul>
      </div>

      <div :if={@mode in [:go_live, :add_test]}>
        <h1 class="mt-3 mb-1 text-lg font-semibold uppercase tracking-wider">
          {(@mode == :go_live && "Go live") || "Add test environment"}
        </h1>
        <p class="mb-4 opacity-70">
          {intro(@mode, @project.slug)} Nothing is created until a person approves the request on <.link
            navigate="/approvals"
            class="underline"
          >/approvals</.link>.
        </p>

        <div :if={@pending} data-pending class="mb-4 rounded border border-info/40 px-3 py-2">
          A request is {status_text(@pending.status)}: {@pending.proposed_action} A new request replaces a waiting one.
        </div>

        <form id="go-live-form" phx-change="change" phx-submit="submit" class="space-y-4">
          <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
            <.text_field name="slug" label="Slug" value={@plan.slug} />
            <.text_field name="name" label="Name" value={@plan.name} />
            <.text_field name="domain" label="Domain" value={@plan.domain} />
            <.text_field
              name="domains"
              label="More domains (comma separated)"
              value={Enum.join(@plan.domains, ", ")}
            />
            <.text_field name="memory_mb" label="Memory (MB)" value={@plan.memory_mb} />
            <.text_field name="cpu_units" label="vCPUs" value={@plan.cpu_units} />
          </div>

          <fieldset>
            <legend class="mb-1 text-xs uppercase tracking-wider opacity-70">Servers</legend>
            <input type="hidden" name="plan[target_servers][]" value="" />
            <label :for={server <- @servers} class="mr-4 inline-flex items-center gap-2">
              <input
                type="checkbox"
                name="plan[target_servers][]"
                value={server}
                checked={server in @plan.target_servers}
                class="checkbox checkbox-sm"
              />
              {server}
            </label>
          </fieldset>

          <fieldset :if={@shared_choices != []}>
            <legend class="mb-1 text-xs uppercase tracking-wider opacity-70">
              Shared services (unticked: the new environment gets its own secret)
            </legend>
            <input type="hidden" name="plan[keep_shared][]" value="" />
            <label :for={b <- @shared_choices} class="mr-4 inline-flex items-center gap-2">
              <input
                type="checkbox"
                name="plan[keep_shared][]"
                value={b.env_var_name}
                checked={
                  Enum.any?(
                    @plan.bindings,
                    &(&1.env_var_name == b.env_var_name and &1.mode == :shared)
                  )
                }
                class="checkbox checkbox-sm"
              /> keep {b.env_var_name} ({b.secret_service})
            </label>
          </fieldset>

          <div class="rounded border border-base-content/10 px-3 py-2">
            <p>Config: {map_size(@plan.config)} keys copied.</p>
            <p :if={@plan.rewritten_config != []}>
              Pointed at the new domains: {Enum.join(@plan.rewritten_config, ", ")}.
            </p>
            <p>
              New secrets to set after approval: {new_secrets(@plan)}. Platform secrets
              ({Enum.join(@plan.platform_secrets, ", ")}) are created when it is provisioned.
            </p>
            <p>Database: empty; migrations run on first boot.</p>
          </div>

          <ul :if={@problems != []} data-problems class="space-y-1 text-error">
            <li :for={p <- @problems}>✗ {p}</li>
          </ul>
          <ul :if={@warnings != []} data-warnings class="space-y-1 text-warning">
            <li :for={w <- @warnings}>! {w}</li>
          </ul>

          <button
            id="go-live-submit"
            type="submit"
            class="btn btn-primary btn-sm"
            disabled={@problems != []}
          >
            Request approval
          </button>
        </form>
      </div>
    </div>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil

  defp text_field(assigns) do
    ~H"""
    <label class="form-control">
      <span class="label-text mb-1 text-xs uppercase tracking-wider">{@label}</span>
      <input
        type="text"
        name={"plan[#{@name}]"}
        value={@value}
        class="input input-bordered input-sm font-mono"
        phx-debounce="300"
      />
    </label>
    """
  end

  defp intro(:go_live, slug), do: "A live environment for #{slug}: same build, new secrets, its own database."

  defp intro(:add_test, slug),
    do: "A test environment for #{slug}: same build setup, new secrets, its own empty database, one instance."

  defp status_text(:awaiting_approval), do: "waiting for approval"
  defp status_text(:approved), do: "approved and being applied"
  defp status_text(other), do: to_string(other)

  defp new_secrets(plan) do
    case for(b <- plan.bindings, b.mode == :new, do: b.env_var_name) do
      [] -> "none"
      names -> Enum.join(names, ", ")
    end
  end

  defp check_id({kind, name}), do: "#{kind}:#{name}"
  defp check_id(id), do: to_string(id)
end

defmodule OpsCenterWeb.Components.AnonymisePanel do
  @moduledoc """
  B-5263: read-only view of a project's anonymisation rules and their
  coverage (`OpsCenter.Anonymise.coverage_for/2`). Shown on the DATABASE tab,
  and on the PIPELINE tab of a test project so a migration that adds a
  personal column without a rule shows up where the build is.

  Column names only: the panel never reads or shows a value.
  """
  use Phoenix.Component

  attr :result, :any, required: true

  def panel(%{result: nil} = assigns), do: ~H""

  def panel(%{result: {:error, reason, message}} = assigns) do
    assigns = assign(assigns, reason: reason, message: message)

    ~H"""
    <section
      data-anonymise
      data-anonymise-verdict={@reason}
      class="mt-6 rounded border border-base-content/10 p-4 font-mono text-xs"
    >
      <.heading />
      <p class="opacity-80">{@message}</p>
      <p :if={@reason == :no_rules} class="mt-2 opacity-60">
        Add <code>.opscenter/anonymise.yml</code>
        next to the migrations: one line per
        personal column (<code>table.column</code>
        → strategy), e.g. <code>users: &lbrace;email: fake_email, name: fake_name&rbrace;</code>.
      </p>
    </section>
    """
  end

  def panel(%{result: {:ok, %{coverage: c} = r}} = assigns) do
    verdict =
      cond do
        c.refused != [] -> :refused
        c.uncovered != [] -> :uncovered
        true -> :covered
      end

    personal = Enum.filter(c.columns, &(&1.kind != :other or &1.verdict == :covered))
    assigns = assign(assigns, c: c, r: r, verdict: verdict, personal: personal)

    ~H"""
    <section
      data-anonymise
      data-anonymise-verdict={@verdict}
      class="mt-6 rounded border border-base-content/10 p-4 font-mono text-xs"
    >
      <.heading />
      <p class="mb-3 opacity-60">
        Rules of build {String.slice(@r.version, 0, 12)} (digest {@r.digest}).
      </p>

      <p :if={@verdict == :covered} class="text-success">
        Every personal and free-text column has a rule.
      </p>

      <div :if={@c.refused != []} class="mb-2 text-error">
        <p>Special-category columns can't be kept; choose another strategy:</p>
        <p :for={x <- @c.refused}><span>{x.table}.{x.column}</span></p>
      </div>

      <div :if={@c.uncovered != []} class="mb-2 text-warning">
        <p>These columns need a rule before test can be refreshed from live:</p>
        <p :for={x <- @c.uncovered}>
          <span>{x.table}.{x.column}</span> needs a rule ({kind_label(x.kind)})
        </p>
      </div>

      <div :if={@c.defaulted != []} class="mb-2 opacity-80">
        <p :for={x <- @c.defaulted}>
          {x.table}.{x.column}: special category, defaults to null
        </p>
      </div>

      <p :if={@c.stale != []} class="mb-2 opacity-60">
        Rules for columns the database no longer has: {Enum.join(@c.stale, ", ")}
      </p>

      <table :if={@personal != []} class="mt-3 w-full">
        <thead class="opacity-60">
          <tr>
            <th class="text-left">Column</th>
            <th class="text-left">Holds</th>
            <th class="text-left">Strategy</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={col <- @personal}>
            <td>{col.table}.{col.column}</td>
            <td>{kind_label(col.kind)}</td>
            <td>{strategy_label(col.strategy)}</td>
          </tr>
        </tbody>
      </table>
    </section>
    """
  end

  defp heading(assigns) do
    ~H"""
    <h3 class="mb-2 text-xs font-semibold uppercase tracking-wider">Anonymisation</h3>
    """
  end

  defp kind_label(:special), do: "special category"
  defp kind_label(:personal), do: "personal"
  defp kind_label(:free_text), do: "free text"
  defp kind_label(:other), do: "other"

  defp strategy_label(nil), do: "—"
  defp strategy_label({:fixed, _}), do: "fixed value"
  defp strategy_label(s), do: to_string(s)
end

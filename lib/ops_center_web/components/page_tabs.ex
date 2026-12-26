defmodule OpsCenterWeb.PageTabs do
  @moduledoc """
  The tab bar of a page whose parts are tabs (B-5397): Servers · VMs ·
  Services, Databases · Backups, Deployments · Builds, Logs · Findings,
  Alerts · Health checks.

  Each tab is a URL (`?tab=`), patched in place, so a tab can be linked and
  survives a reload. The first tab is the page's own path. `tab_param/2`
  reads the active tab from the params, falling back to the first.
  """
  use Phoenix.Component

  attr :path, :string, required: true, doc: "the page's path, e.g. /servers"
  attr :tabs, :list, required: true, doc: "`{id, label}` pairs; the first is the default"
  attr :active, :atom, required: true

  def page_tabs(assigns) do
    ~H"""
    <nav aria-label="Tabs" role="tablist" class="tabs tabs-border mb-6">
      <.link
        :for={{{id, label}, i} <- Enum.with_index(@tabs)}
        patch={tab_href(@path, id, i)}
        role="tab"
        aria-selected={to_string(id == @active)}
        class={["tab", id == @active && "tab-active"]}
      >
        {label}
      </.link>
    </nav>
    """
  end

  @doc "The active tab id from `params[\"tab\"]`; unknown or missing → the first tab."
  @spec tab_param(map(), [{atom(), String.t()}]) :: atom()
  def tab_param(params, [{default, _} | _] = tabs) do
    wanted = params["tab"]
    Enum.find_value(tabs, default, fn {id, _} -> if Atom.to_string(id) == wanted, do: id end)
  end

  defp tab_href(path, _id, 0), do: path
  defp tab_href(path, id, _i), do: "#{path}?tab=#{id}"
end

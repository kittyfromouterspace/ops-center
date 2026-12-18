defmodule OpsCenterWeb.LiveAwait do
  @moduledoc """
  B-3314: mission tab data loads inside Task.Supervisor, so results land in the
  LiveView's mailbox a few milliseconds after `live/2` returns. This helper
  waits until a tab's background load has been applied.

  `:sys.get_state/1` makes the GenServer process its mailbox, so polling it
  both checks the flag and drains the pending result messages — no fixed
  sleeps, only a bounded retry on genuinely asynchronous work.
  """

  @default_timeout 2_000
  @poll_interval 5

  @doc """
  Waits until `tab_loading[key]` is no longer `true` and returns the view.
  """
  def await_tab(view, key, timeout \\ @default_timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    loop(view, key, deadline)
    view
  end

  @doc "Waits for the load, then returns the re-rendered HTML."
  def await_html(view, key, timeout \\ @default_timeout) do
    view |> await_tab(key, timeout) |> Phoenix.LiveViewTest.render()
  end

  defp loop(view, key, deadline) do
    loading? =
      view.pid
      |> :sys.get_state()
      |> assigns()
      |> Map.get(:tab_loading, %{})
      |> Map.get(key) == true

    cond do
      not loading? ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise "tab #{inspect(key)} still loading after #{deadline}ms"

      true ->
        Process.sleep(@poll_interval)
        loop(view, key, deadline)
    end
  end

  defp assigns(%{socket: %{assigns: assigns}}), do: assigns
  defp assigns(%{assigns: assigns}), do: assigns
end

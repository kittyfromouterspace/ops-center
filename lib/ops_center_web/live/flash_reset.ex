defmodule OpsCenterWeb.FlashReset do
  @moduledoc """
  Removes the previous flash when a person takes the next action (B-5396).

  A flash used to stay until it was clicked away. The page then showed the
  result of an earlier action next to, or on top of, the result of the
  current one: info and error toasts share one corner of the screen.

  Mounted for every signed-in LiveView (see the router's live sessions). It
  runs before the page's own `handle_event/3`, so a message that handler
  puts is shown. A form's change event (typing) leaves the message alone;
  so do events sent to a LiveComponent, which do not pass through here.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, clear_flash: 1]

  def on_mount(:default, _params, _session, socket) do
    {:cont,
     attach_hook(socket, :flash_reset, :handle_event, fn event, params, socket ->
       if clears?(event, params) and socket.assigns.flash != %{} do
         {:cont, clear_flash(socket)}
       else
         {:cont, socket}
       end
     end)}
  end

  @doc "Whether this event is an action (a click or a submit), not typing."
  @spec clears?(String.t(), map()) :: boolean()
  def clears?(_event, %{"_target" => _}), do: false
  def clears?(_event, _params), do: true
end

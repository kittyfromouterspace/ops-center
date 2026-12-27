defmodule OpsCenterWeb.Live.InboxActions do
  @moduledoc """
  The events behind `OpsCenterWeb.InboxComponents.waiting_for_you/1`
  (B-5425), shared by every page that shows the section.

  A page calls `assign_inbox/1` in `mount/3`, renders the component with
  `@inbox`, `@inbox_open`, `@inbox_people` and `@inbox_error`, and delegates
  the `inbox_*` events:

      def handle_event("inbox_" <> _ = event, params, socket),
        do: {:noreply, InboxActions.handle(event, params, socket)}

  Every action runs as the signed-in user, so the ticket's policies decide:
  an event for a ticket that is not theirs changes nothing.
  """
  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox
  alias OpsCenterWeb.ErrorMessage

  @doc "Loads the two lists and resets the open form."
  def assign_inbox(socket) do
    socket
    |> assign(inbox_open: nil, inbox_people: [], inbox_error: nil)
    |> reload()
  end

  @doc "Reads the lists again and brings the sidebar badge along."
  def reload(socket) do
    waiting = Inbox.waiting(socket.assigns.current_user)

    socket
    |> assign(:inbox, waiting)
    |> assign(:sidebar_inbox_count, Inbox.counts_of(waiting).total)
  end

  @doc "Handles one `inbox_*` event; returns the socket."
  def handle(event, params, socket)

  def handle("inbox_accept", %{"number" => number}, socket) do
    act(socket, number, &BacklogItem.accept_assignment(&1, %{}, actor: &2))
  end

  def handle("inbox_open", %{"form" => form, "number" => number}, socket) when form in ["decline", "hand_on"] do
    case ticket(socket, number) do
      nil ->
        socket

      ticket when form == "decline" ->
        assign(socket, inbox_open: {:decline, ticket.number}, inbox_error: nil)

      ticket ->
        assign(socket,
          inbox_open: {:hand_on, ticket.number},
          inbox_people: Inbox.candidates(ticket, socket.assigns.current_user),
          inbox_error: nil
        )
    end
  end

  def handle("inbox_close", _params, socket), do: assign(socket, inbox_open: nil, inbox_error: nil)

  def handle("inbox_decline", %{"decline" => %{"number" => number} = params}, socket) do
    case String.trim(params["reason"] || "") do
      "" -> assign(socket, :inbox_error, "Say why you are declining #{number}.")
      reason -> act(socket, number, &BacklogItem.decline_assignment(&1, reason, %{}, actor: &2))
    end
  end

  def handle("inbox_hand_on", %{"hand_on" => %{"number" => number} = params}, socket) do
    case String.trim(params["to"] || "") do
      "" ->
        assign(socket, :inbox_error, "Choose who #{number} goes to.")

      to ->
        note = String.trim(params["note"] || "")
        args = if note == "", do: %{}, else: %{note: note}
        act(socket, number, &BacklogItem.assign(&1, to, args, actor: &2))
    end
  end

  def handle(_event, _params, socket), do: socket

  # Only a ticket in the person's own list can be acted on from here.
  defp ticket(socket, number), do: Enum.find(socket.assigns.inbox.assigned, &(&1.number == number))

  defp act(socket, number, fun) do
    actor = socket.assigns.current_user

    with %{} <- ticket(socket, number),
         {:ok, %BacklogItem{} = item} <- BacklogItem.by_number(number, actor: actor),
         {:ok, _} <- fun.(item, actor) do
      socket |> assign(inbox_open: nil, inbox_error: nil) |> reload()
    else
      nil -> socket
      {:error, error} -> assign(socket, :inbox_error, ErrorMessage.message(error))
      _ -> socket
    end
  end
end

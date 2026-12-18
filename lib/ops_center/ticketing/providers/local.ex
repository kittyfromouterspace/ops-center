defmodule OpsCenter.Ticketing.Providers.Local do
  @moduledoc """
  The built-in provider: the DB backlog IS the system of record.

  Zero-config default. Every callback is a no-op success — the item's
  own row already carries title/body/comments/status, so there is
  nothing to create, update or fetch elsewhere.
  """

  @behaviour OpsCenter.Ticketing.Provider

  @impl true
  def create_issue(_item), do: {:ok, empty_ref()}

  @impl true
  def update_issue(_item), do: {:ok, empty_ref()}

  @impl true
  def comment_issue(_item, _body), do: :ok

  @impl true
  def fetch_issue(_item), do: {:ok, %{title: nil, body: nil, provider_status: nil}}

  @impl true
  def parse_webhook(_event, _payload), do: :ignore

  defp empty_ref, do: %{external_key: nil, external_url: nil, provider_status: nil}
end

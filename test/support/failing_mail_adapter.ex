defmodule OpsCenter.FailingMailAdapter do
  @moduledoc """
  A Swoosh adapter that refuses every mail, for tests of what happens when
  the mail provider is down.
  """
  use Swoosh.Adapter

  @impl true
  def deliver(_email, _config), do: {:error, {503, "provider unavailable"}}
end

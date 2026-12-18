defmodule OpsCenter.Mailer.DisabledAdapter do
  @moduledoc """
  Swoosh adapter for installations without a mail provider.

  Delivery succeeds without sending anything, so flows that send mail (user
  approval, password reset) keep working instead of crashing. A warning names
  the subject only: recipient addresses are personal data and stay out of logs.

  Selected by `config/runtime.exs` when no provider is configured.
  """
  use Swoosh.Adapter

  require Logger

  @impl true
  def deliver(%Swoosh.Email{subject: subject}, _config) do
    Logger.warning("OpsCenter.Mailer: mail disabled (no provider configured), dropped #{inspect(subject)}")

    {:ok, %{id: "mail-disabled"}}
  end
end

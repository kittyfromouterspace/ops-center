defmodule OpsCenterWeb.StepUpPrompt do
  @moduledoc """
  The prompt for a fresh TOTP code, shown on the page whose action needs it
  (B-5393). `OpsCenterWeb.StepUp` decides when it shows and handles its two
  events; the app layout renders it for every LiveView.
  """
  use OpsCenterWeb, :html

  alias Phoenix.LiveView.JS

  attr :state, :map, required: true, doc: "`%{error: nil | String.t()}` from OpsCenterWeb.StepUp"

  def prompt(assigns) do
    ~H"""
    <div
      id="step-up-prompt"
      role="dialog"
      aria-modal="true"
      aria-labelledby="step-up-title"
      class="fixed inset-0 z-50 flex items-center justify-center p-4 bg-base-300/80 backdrop-blur-sm"
      phx-window-keydown="step_up_cancel"
      phx-key="escape"
    >
      <div class="cyber-card p-6 w-full max-w-sm">
        <h2 id="step-up-title" class="text-sm font-bold tracking-wider text-primary uppercase">
          Confirm with your authenticator
        </h2>
        <p class="text-xs text-base-content/60 mt-2">
          This action needs a code from the last 10 minutes. Enter one and the action continues;
          nothing you typed is lost.
        </p>

        <form id="step-up-form" phx-submit="step_up_confirm" class="mt-4 space-y-3">
          <label
            for="step-up-code"
            class="label text-xs tracking-wider uppercase text-base-content/60"
          >
            6-digit code, or a backup code
          </label>
          <input
            type="text"
            id="step-up-code"
            name="code"
            autocomplete="one-time-code"
            autocapitalize="none"
            spellcheck="false"
            class="input input-bordered w-full font-mono text-lg tracking-widest text-center"
            phx-mounted={JS.focus()}
            required
          />

          <p :if={@state[:error]} id="step-up-error" role="alert" class="text-error text-xs">
            {@state[:error]}
          </p>

          <div class="flex justify-end gap-2 pt-1">
            <button
              type="button"
              id="step-up-cancel"
              class="btn btn-ghost btn-sm tracking-wider"
              phx-click="step_up_cancel"
            >
              Cancel
            </button>
            <button
              type="submit"
              class="btn btn-primary btn-sm tracking-wider"
              phx-disable-with="Checking…"
            >
              Confirm
            </button>
          </div>
        </form>
      </div>
    </div>
    """
  end
end

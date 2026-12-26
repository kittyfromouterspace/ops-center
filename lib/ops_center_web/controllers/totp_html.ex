defmodule OpsCenterWeb.TotpHTML do
  @moduledoc """
  The second-factor page (B-5392). Plain HTML forms: see
  `OpsCenterWeb.TotpController`.
  """
  use OpsCenterWeb, :html

  embed_templates "totp_html/*"

  attr :step_up, :boolean, required: true
  attr :return_to, :string, default: nil

  @doc "The fields every form on the page carries: CSRF token and step-up target."
  def form_context(assigns) do
    ~H"""
    <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
    <input :if={@step_up} type="hidden" name="step_up" value="1" />
    <input :if={@step_up && @return_to} type="hidden" name="return_to" value={@return_to} />
    """
  end
end

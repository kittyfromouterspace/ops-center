defmodule OpsCenterWeb.TotpHTML do
  @moduledoc """
  The second-factor page (B-5392). Plain HTML forms: see
  `OpsCenterWeb.TotpController`.
  """
  use OpsCenterWeb, :html

  embed_templates "totp_html/*"
end

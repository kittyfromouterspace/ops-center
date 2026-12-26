defmodule OpsCenterWeb.AuthPageHTML do
  @moduledoc """
  Templates of the pages before the app (B-5407). Each one is a card in
  `OpsCenterWeb.Layouts.auth/1` with plain HTML forms: see
  `OpsCenterWeb.AuthPageController`.
  """
  use OpsCenterWeb, :html

  embed_templates "auth_page_html/*"
end

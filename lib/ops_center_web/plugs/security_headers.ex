defmodule OpsCenterWeb.Plugs.SecurityHeaders do
  @moduledoc """
  Adds security headers to browser responses.
  Content-Security-Policy, HSTS, Referrer-Policy, Permissions-Policy.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    conn
    |> put_resp_header("content-security-policy", csp())
    |> put_resp_header("strict-transport-security", "max-age=31536000; includeSubDomains")
    |> put_resp_header("referrer-policy", "strict-origin-when-cross-origin")
    |> put_resp_header(
      "permissions-policy",
      "camera=(), microphone=(), geolocation=(), payment=()"
    )
    |> put_resp_header("x-permitted-cross-domain-policies", "none")
  end

  @doc """
  The policy. `form_action` adds form targets beyond 'self' for one response:
  only the GitHub App manifest page (B-5294) posts a form to github.com.
  """
  def csp(form_action \\ []) do
    Enum.join(
      [
        "default-src 'self'",
        "script-src 'self'",
        "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
        "font-src 'self' https://fonts.gstatic.com",
        "img-src 'self' data: https:",
        "connect-src 'self' wss: ws:",
        "frame-ancestors 'none'",
        "base-uri 'self'",
        Enum.join(["form-action 'self'" | form_action], " ")
      ],
      "; "
    )
  end
end

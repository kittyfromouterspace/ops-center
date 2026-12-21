defmodule OpsCenter.Site do
  @moduledoc """
  Per-installation public identity (B-4729 scrub).

  Everything organisation-specific — public URL, ACME contact, mail
  from-address — is configuration, with documentation-example defaults
  (`*.example.org`, RFC 2606) so a fresh install boots sensibly and no
  real deployment's identity is baked into the code. A real install sets:

      config :ops_center,
        public_url: "https://ops.example.org",
        acme_email: "admin@example.com",
        mailer_from: {"OpsCenter", "ops@example.org"}

  (typically from the environment in `config/runtime.exs`, with the actual
  values living in the organisation's ops-center-mgmt fork).
  """

  @doc "Public base URL of this OpsCenter (no trailing slash)."
  @spec public_url() :: String.t()
  def public_url do
    Application.get_env(:ops_center, :public_url, "https://ops-center.example.org")
  end

  @doc "Host part of `public_url/0`."
  @spec public_host() :: String.t() | nil
  def public_host do
    public_url() |> URI.parse() |> Map.get(:host)
  end

  @doc "ACME (Let's Encrypt) contact email."
  @spec acme_email() :: String.t()
  def acme_email do
    Application.get_env(:ops_center, :acme_email, "admin@example.com")
  end

  @doc "`{name, address}` From for transactional mail (Swoosh)."
  @spec mailer_from() :: {String.t(), String.t()}
  def mailer_from do
    Application.get_env(:ops_center, :mailer_from, {"OpsCenter", "ops@example.org"})
  end
end

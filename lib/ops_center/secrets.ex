defmodule OpsCenter.Secrets do
  @moduledoc false
  use AshAuthentication.Secret

  def secret_for([:authentication, :tokens, :signing_secret], OpsCenter.Accounts.User, _opts, _context) do
    Application.fetch_env(:ops_center, :token_signing_secret)
  end

  def secret_for([:issuer_url], OpsCenter.Oauth2Server, _opts, _context) do
    Application.fetch_env(:ops_center, :oauth2_issuer_url)
  end

  def secret_for([:resource_url], OpsCenter.Oauth2Server, _opts, _context) do
    Application.fetch_env(:ops_center, :oauth2_resource_url)
  end

  def secret_for([:signing_secret], OpsCenter.Oauth2Server, _opts, _context) do
    Application.fetch_env(:ops_center, :oauth2_signing_secret)
  end
end

defmodule OpsCenter.Accounts do
  @moduledoc false
  use Ash.Domain,
    otp_app: :ops_center

  resources do
    resource OpsCenter.Accounts.Token
    resource OpsCenter.Accounts.User
    resource OpsCenter.Accounts.BackupCode
    resource OpsCenter.Accounts.AuthEvent
    resource OpsCenter.Accounts.ApiKey
    resource OpsCenter.Accounts.OauthClient
    resource OpsCenter.Accounts.OauthAuthorizationCode
    resource OpsCenter.Accounts.OauthRefreshToken
    resource OpsCenter.Accounts.OauthConsent
  end
end

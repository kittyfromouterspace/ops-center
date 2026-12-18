defmodule OpsCenter.Monitoring.Rules.SecretRotationDueTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.SecretRotationDue

  @now ~U[2026-11-25 12:00:00Z]

  defp secret(service, key, days_old), do: %{service: service, key: key, updated_at: DateTime.shift(@now, day: -days_old)}

  defp binding(project, var, service, key, active \\ true),
    do: %{project_slug: project, env_var_name: var, secret_service: service, secret_key: key, is_active: active}

  test "one finding per project, counting only bound secrets past the age" do
    secrets = [
      secret("ops_center", "cloak_key", 206),
      secret("ops_center", "fleet_ssh_user_ca", 0),
      secret("system", "upgrade_auth_token", 206),
      secret("blog", "db_password", 300),
      secret("orphan", "never_bound", 999)
    ]

    bindings = [
      binding("ops_center", "CLOAK_KEY", "ops_center", "cloak_key"),
      binding("ops_center", "FLEET_SSH_USER_CA", "ops_center", "fleet_ssh_user_ca"),
      binding("ops_center", "UPGRADE_AUTH_TOKEN", "system", "upgrade_auth_token"),
      binding("blog", "UPGRADE_AUTH_TOKEN", "system", "upgrade_auth_token"),
      binding("blog", "DB_PASSWORD", "blog", "db_password"),
      binding("blog", "OFF", "blog", "db_password", false),
      binding("blog", "MISSING", "nope", "nope")
    ]

    assert [blog, ops] = SecretRotationDue.findings_for(secrets, bindings, @now)

    assert blog.project == "blog"
    assert blog.metadata["count"] == 2
    assert blog.metadata["oldest_days"] == 300
    assert hd(blog.metadata["env_vars"]) == "DB_PASSWORD"

    assert ops.project == "ops_center"
    assert ops.metadata["count"] == 2
    refute "FLEET_SSH_USER_CA" in ops.metadata["env_vars"]
    assert ops.severity == :info
  end

  test "B-3233: sealed config is not rotation debt" do
    secrets = [
      secret("ops_center", "cloak_key", 206),
      Map.put(secret("ops_center", "fc_default_host", 300), :rotatable, false),
      Map.put(secret("blog", "db_ssl", 300), :rotatable, false)
    ]

    bindings = [
      binding("ops_center", "CLOAK_KEY", "ops_center", "cloak_key"),
      binding("ops_center", "FC_DEFAULT_HOST", "ops_center", "fc_default_host"),
      binding("blog", "DB_SSL", "blog", "db_ssl")
    ]

    assert [ops] = SecretRotationDue.findings_for(secrets, bindings, @now)
    assert ops.metadata["env_vars"] == ["CLOAK_KEY"]
  end

  test "nothing is due when every bound secret is fresh" do
    assert [] =
             SecretRotationDue.findings_for(
               [secret("a", "k", 10)],
               [binding("a", "K", "a", "k")],
               @now
             )
  end

  test "the report never carries a secret value" do
    [finding] =
      SecretRotationDue.findings_for(
        [Map.put(secret("a", "k", 400), :encrypted_value, "CIPHERTEXT")],
        [binding("a", "K", "a", "k")],
        @now
      )

    refute inspect(finding) =~ "CIPHERTEXT"
  end
end

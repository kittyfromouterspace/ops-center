defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxConfigMigrateTest do
  @moduledoc """
  B-51: a config-only apply keeps the running version, so the control plane
  tells the host to skip `bin/migrate` unless the database settings in the env
  changed (the host compares the env before and after on these prefixes).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator

  test "config applies skip migrate unless a database key changes" do
    opts = Actuator.config_migrate_opts()
    # Never a bare `run_migrations: false`: only a host that compares the env
    # may skip, and it decides.
    refute Keyword.has_key?(opts, :run_migrations)
    prefixes = opts[:migrate_if_env_changed]

    for key <- ~w(DATABASE_URL DB_HOST MYSQL_DATABASE MARIADB_HOST POSTGRES_DB PGHOST),
        do: assert(String.starts_with?(key, prefixes), key)

    refute String.starts_with?("FEATURE_FLAG", prefixes)
  end

  test "config_opts carries the policy" do
    src =
      File.read!(
        Path.expand(
          "../../../../../lib/ops_center/control_plane/reconciler/actuators/fusebox.ex",
          __DIR__
        )
      )

    [body] = Regex.run(~r/defp config_opts\(.*?\n  end\n/s, src)
    assert body =~ "config_migrate_opts()"
  end
end

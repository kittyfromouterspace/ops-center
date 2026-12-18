import Config

config :ops_center, OpsCenter.Infrastructure.AnsibleRunner,
  infrastructure_path: System.get_env("INFRASTRUCTURE_PATH", "/app/infrastructure")

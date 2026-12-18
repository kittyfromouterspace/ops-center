defmodule OpsCenter.FleetSeedFixture do
  @moduledoc """
  A neutral example fleet for the release seeds (`:fleet_seed` config):
  two compute hosts, two build hosts and one database voter VM.
  """

  def config do
    %{
      host_classes: %{
        "compute" => ~w(compute-1 compute-2),
        "build_hosts" => ~w(build-1 build-2),
        "db_voters" => ~w(voter-1)
      },
      meili_disabled_hosts: ~w(build-1),
      build_server_hosts: ~w(compute-1),
      backup_hosts: ~w(voter-1),
      zfs_replicate_hosts: ~w(compute-2),
      servers: [
        %{
          name: "compute-1",
          host_type: :server,
          class: "compute",
          capabilities: ~w(firecracker fusebox haproxy_serve meili_serve postgres)
        },
        %{
          name: "compute-2",
          host_type: :server,
          class: "compute",
          capabilities: ~w(firecracker fusebox haproxy_serve meili_serve postgres)
        },
        %{
          name: "build-1",
          host_type: :server,
          class: "build_hosts",
          capabilities: ~w(firecracker fusebox runner)
        },
        %{
          name: "build-2",
          host_type: :server,
          class: "build_hosts",
          capabilities: ~w(firecracker fusebox meili_build runner)
        },
        %{
          name: "voter-1",
          host_type: :vm,
          class: "db_voters",
          capabilities: ~w(postgres_voter tarsnap_backup)
        }
      ],
      decommissioned_servers: [
        %{name: "old-1", decommissioned_on: "2026-06-17"},
        %{name: "old-2", decommissioned_on: "2026-06-17"}
      ]
    }
  end

  @doc "Install the example fleet for one test; restored on exit."
  def install do
    previous = Application.fetch_env(:ops_center, :fleet_seed)
    Application.put_env(:ops_center, :fleet_seed, config())

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ops_center, :fleet_seed, value)
        :error -> Application.delete_env(:ops_center, :fleet_seed)
      end
    end)

    :ok
  end
end

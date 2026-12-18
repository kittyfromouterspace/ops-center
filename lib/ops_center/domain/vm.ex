defmodule OpsCenter.Domain.Vm do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.Vm
  alias OpsCenter.Infrastructure.FirecrackerManager

  postgres do
    table "vms"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :destroy
    define :start_vm, args: [:vm_id]
    define :stop_vm, args: [:vm_id]
    define :restart_vm, args: [:vm_id]
    define :ssh, args: [:vm_id]
    define :logs, args: [:vm_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :name,
        :vm_id,
        :status,
        :guest_ip,
        :memory_mb,
        :cpu_units,
        :image_path,
        :started_at,
        :pid,
        :metadata,
        :server_id,
        :project_id
      ]
    end

    update :update do
      accept [
        :name,
        :vm_id,
        :status,
        :guest_ip,
        :memory_mb,
        :cpu_units,
        :image_path,
        :started_at,
        :pid,
        :metadata
      ]
    end

    action :start_vm, :string do
      argument :vm_id, :uuid, allow_nil?: false

      run fn input, _context ->
        case Ash.get(Vm, input.arguments.vm_id, authorize?: false) do
          {:ok, vm} ->
            server = Ash.get!(Server, vm.server_id, authorize?: false)
            host = server.ip_address

            case FirecrackerManager.start_vm(host, vm.vm_id,
                   image: vm.image_path || "default",
                   memory: vm.memory_mb || 512,
                   cpu: vm.cpu_units || 1,
                   ip: vm.guest_ip
                 ) do
              {:ok, _} -> {:ok, "VM #{vm.name} started"}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    action :stop_vm, :string do
      argument :vm_id, :uuid, allow_nil?: false
      argument :force, :boolean, default: false

      run fn input, _context ->
        case Ash.get(Vm, input.arguments.vm_id, authorize?: false) do
          {:ok, vm} ->
            server = Ash.get!(Server, vm.server_id, authorize?: false)
            host = server.ip_address

            case FirecrackerManager.stop_vm(host, vm.vm_id, force: input.arguments.force) do
              :ok -> {:ok, "VM #{vm.name} stopped"}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    action :restart_vm, :string do
      argument :vm_id, :uuid, allow_nil?: false

      run fn input, _context ->
        case Ash.get(Vm, input.arguments.vm_id, authorize?: false) do
          {:ok, vm} ->
            server = Ash.get!(Server, vm.server_id, authorize?: false)
            host = server.ip_address

            with :ok <-
                   FirecrackerManager.stop_vm(host, vm.vm_id),
                 {:ok, _} <-
                   FirecrackerManager.start_vm(host, vm.vm_id,
                     image: vm.image_path || "default",
                     memory: vm.memory_mb || 512,
                     cpu: vm.cpu_units || 1,
                     ip: vm.guest_ip
                   ) do
              {:ok, "VM #{vm.name} restarted"}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    action :ssh, :string do
      argument :vm_id, :uuid, allow_nil?: false

      run fn input, _context ->
        case Ash.get(Vm, input.arguments.vm_id, authorize?: false) do
          {:ok, vm} ->
            {:ok, "ssh root@#{vm.guest_ip || "unknown"}"}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    action :logs, :string do
      argument :vm_id, :uuid, allow_nil?: false
      argument :lines, :integer, default: 100

      run fn input, _context ->
        case Ash.get(Vm, input.arguments.vm_id, authorize?: false) do
          {:ok, vm} ->
            server = Ash.get!(Server, vm.server_id, authorize?: false)
            host = server.ip_address

            case FirecrackerManager.vm_logs(host, vm.vm_id, lines: input.arguments.lines) do
              {:ok, output} -> {:ok, output}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:start_vm, :stop_vm, :restart_vm, :ssh, :logs]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      # Project owners, admins, and members can manage VMs (not viewers)
      authorize_if expr(
                     exists(
                       project.memberships,
                       user_id == ^actor(:id) and role in [:owner, :admin, :member]
                     )
                   )
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :vm_id, :string do
      allow_nil? false
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:running, :stopped, :starting, :stopping, :error]
      default :stopped
      public? true
    end

    attribute :guest_ip, :string do
      public? true
    end

    attribute :memory_mb, :integer do
      public? true
    end

    attribute :cpu_units, :integer do
      public? true
    end

    attribute :image_path, :string do
      public? true
    end

    attribute :started_at, :utc_datetime do
      public? true
    end

    attribute :pid, :integer do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :server, Server
    belongs_to :project, OpsCenter.Domain.Project
    has_many :metrics, OpsCenter.Domain.Metric
  end

  identities do
    identity :unique_vm_id, [:vm_id]
  end
end

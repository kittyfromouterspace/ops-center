defmodule OpsCenter.Release.Bootstrap do
  @moduledoc """
  First-install commands for a release, where Mix is not available.

  Run them against the running control plane:

      bin/ops_center rpc 'OpsCenter.Release.Bootstrap.create_admin("you@example.org")'
      bin/ops_center rpc 'OpsCenter.Release.Bootstrap.register_server("server1", ip_address: "203.0.113.10")'

  Both are idempotent: re-running them during a bring-up changes nothing that
  is already right.
  """

  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.Server
  alias OpsCenter.Topology

  require Ash.Query

  @doc """
  Creates (or promotes) an active platform admin.

  Without `password:` a random password is generated and returned once, so it
  can be printed to the operator's terminal; sign in and change it. An existing
  user keeps its password and is only approved and promoted (`nil` is returned
  in place of a password).
  """
  @spec create_admin(String.t(), keyword()) :: {:ok, User.t(), String.t() | nil}
  def create_admin(email, opts \\ []) when is_binary(email) do
    case find_user(email) do
      nil ->
        {password, generated} =
          case Keyword.get(opts, :password) do
            nil -> then(generated_password(), &{&1, &1})
            given -> {given, nil}
          end

        user =
          User
          |> Ash.Changeset.for_create(
            :register_with_password,
            %{email: email, password: password, password_confirmation: password},
            authorize?: false
          )
          |> Ash.create!()
          |> activate_admin()

        report("admin #{email} created")
        if generated, do: report("generated password (shown once): #{generated}")
        {:ok, user, generated}

      user ->
        user = activate_admin(user)
        report("admin #{email} already existed: approved and promoted, password unchanged")
        {:ok, user, nil}
    end
  end

  @doc """
  Registers a fleet host, or updates its address if it is already registered.
  A new host starts `:online`; an existing host keeps its status.

  The mesh (WireGuard) address comes from `OpsCenter.Topology` for the name.
  Options: `ip_address:` (required, the host's public address), `host_type:`
  (`:server` for a fusebox-backed compute host, the default; `:vm` for a host
  without fusebox such as a database voter), `hostname:`.
  """
  @spec register_server(String.t(), keyword()) :: {:ok, Server.t()} | {:error, term()}
  def register_server(name, opts) when is_binary(name) do
    attrs =
      %{
        name: name,
        hostname: Keyword.get(opts, :hostname, name),
        ip_address: Keyword.fetch!(opts, :ip_address),
        host_type: Keyword.get(opts, :host_type, :server),
        wireguard_ip: Topology.wireguard_ip(name)
      }

    result =
      case Server |> Ash.Query.filter(name == ^name) |> Ash.read_one(authorize?: false) do
        {:ok, nil} -> Server.create(Map.put(attrs, :status, :online), authorize?: false)
        {:ok, server} -> Server.update(server, attrs, authorize?: false)
        {:error, _} = error -> error
      end

    with {:ok, server} <- result do
      report("server #{name} registered (mesh #{server.wireguard_ip || "none"}, #{server.host_type})")

      {:ok, server}
    end
  end

  defp find_user(email) do
    User |> Ash.Query.filter(email == ^email) |> Ash.read_one!(authorize?: false)
  end

  defp activate_admin(user) do
    user
    |> Ash.Changeset.for_update(:approve_user, %{}, authorize?: false)
    |> Ash.update!()
    |> Ash.Changeset.for_update(:set_role, %{platform_role: :admin}, authorize?: false)
    |> Ash.update!()
  end

  defp generated_password, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp report(line), do: IO.puts(line)
end

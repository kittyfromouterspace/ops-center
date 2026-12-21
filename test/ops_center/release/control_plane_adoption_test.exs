defmodule OpsCenter.Release.ControlPlaneAdoptionTest do
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.Server
  alias OpsCenter.Release.Bootstrap

  require Ash.Query

  @running String.duplicate("a", 64)
  @next String.duplicate("b", 64)
  @ref String.duplicate("c", 40)

  # What the Ansible-written env of a running control plane looks like
  # (placeholder values).
  @env %{
    "SECRET_KEY_BASE" => "skb-test-value-0123456789",
    "TOKEN_SIGNING_SECRET" => "tss-test-value",
    "OAUTH2_SIGNING_SECRET" => "oauth-test-value",
    "CLOAK_KEYS" => "cloak-test-value",
    "DATABASE_URL" => "ecto://ops_center:p%2Fw%2Bd%3D@172.20.1.1:6432/ops_center",
    "GITHUB_WEBHOOK_SECRET" => "ghw-test-value",
    "HOST_DAEMON_TOKEN" => "hdt-test-value",
    "UPGRADE_AUTH_TOKEN" => "uat-test-value",
    "RELEASE_COOKIE" => "cookie-test-value",
    "PHX_HOST" => "ops.example.org",
    "FLEET_SERVERS" => "server1,server2",
    "FC_HOST_SSH_KEY" => "/root/.ssh/host_key",
    "FC_HOST_SSH_USER" => "root",
    "FC_SSH_KEY" => "/var/lib/firecracker/ssh/exec_key",
    "INFRASTRUCTURE_PATH" => "/opt/app/infrastructure",
    "ACME_EMAIL" => "certs@example.net",
    "ACME_HTTP01_PORT" => "8888",
    "VICTORIALOGS_SELECT_PASSWORD" => "vls-test-value",
    "FC_HOST_SERVER1" => "172.20.1.1",
    "FUSEBOX_MGMT_IP_SERVER1" => "10.80.1.1",
    "PEER_SERVER_IP" => "10.80.2.1",
    "FC_DEFAULT_HOST" => "172.20.1.1",
    "GITHUB_CLIENT_ID" => ""
  }

  setup do
    for name <- ~w(server1 server2) do
      with_io(fn -> {:ok, _} = Bootstrap.register_server(name, ip_address: "192.0.2.10") end)
    end

    {{:ok, [ops_center | _]}, _} =
      with_io(fn -> Bootstrap.register_platform(version: "v1.1.1") end)

    previous =
      for k <- ~w(FUSEBOX_COOKIE INTERNAL_API_TOKEN), into: %{}, do: {k, System.get_env(k)}

    System.put_env("FUSEBOX_COOKIE", "fusebox-cookie-test")
    System.put_env("INTERNAL_API_TOKEN", "iat-test-value")

    on_exit(fn ->
      for {k, v} <- previous, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    %{project: ops_center}
  end

  defp prepare(opts \\ []) do
    opts = Keyword.merge([servers: ["server1", "server2"], env: @env], opts)
    {result, _io} = with_io(fn -> Bootstrap.prepare_control_plane(opts) end)
    result
  end

  defp adopt(opts \\ []) do
    opts = Keyword.merge([servers: ["server1", "server2"], artifact_hash: @next], opts)
    {result, _io} = with_io(fn -> Bootstrap.adopt_control_plane(opts) end)
    result
  end

  defp intent(project),
    do: ProjectIntent |> Ash.Query.filter(project_id == ^project.id) |> Ash.read_one!(authorize?: false)

  defp stored(service, key) do
    {:ok, %{encrypted_value: enc}} =
      Secret.get_by_service_and_key(service, key, authorize?: false)

    {:ok, value} = OpsCenter.Vault.decrypt(enc)
    value
  end

  defp running_replicas(project, version) do
    for name <- ~w(server1 server2) do
      {:ok, server} = Server.by_name(name, authorize?: false)

      ReplicaState.create!(
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          vm_name: "ops-center-" <> String.slice(version, 0, 12),
          observed_version: version,
          health: :ok
        },
        authorize?: false
      )
    end
  end

  defp built(project, hash) do
    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: hash,
        artifact_kind: :tarball,
        source_ref: @ref,
        source_branch: project.branch,
        present_on_servers: ["server1", "server2"],
        status: :ready
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  describe "prepare_control_plane/1" do
    test "moves the running settings into OpsCenter without exposing a value", %{project: project} do
      assert {:ok, report} = prepare()

      project = Ash.get!(Project, project.id, authorize?: false)
      assert project.domain == "ops.example.org"
      assert project.network_id == 1
      assert Project.cluster_bridge(project) == "br-ops-center"
      assert project.target_servers == ["server1", "server2"]
      assert project.release_cookie == "cookie-test-value"

      assert project.config["FLEET_SERVERS"] == "server1,server2"
      assert project.config["INFRASTRUCTURE_PATH"] == "/opt/app/infrastructure"
      # Runtime certificates must keep using the email the sudo rule pins.
      assert project.config["ACME_EMAIL"] == "certs@example.net"
      assert project.config["ACME_HTTP01_PORT"] == "8888"
      refute Map.has_key?(project.config, "FC_HOST_SERVER1")

      bindings =
        [authorize?: false] |> ContainerBinding.list_all!() |> Map.new(&{&1.env_var_name, &1})

      for key <-
            ~w(SECRET_KEY_BASE TOKEN_SIGNING_SECRET OAUTH2_SIGNING_SECRET CLOAK_KEYS DB_PASSWORD
                    GITHUB_WEBHOOK_SECRET HOST_DAEMON_TOKEN UPGRADE_AUTH_TOKEN
                    VICTORIALOGS_SELECT_PASSWORD) do
        assert %{via: :env_file, project_slug: "ops_center"} = bindings[key], "#{key} not bound"
      end

      refute Map.has_key?(bindings, "GITHUB_CLIENT_ID")
      assert stored("ops_center", "db_password") == "p/w+d="
      assert stored("ops_center", "cloak_keys") == "cloak-test-value"
      # B-5113: the log store's select password, where SelectPassword keeps it.
      assert stored("ops_center", "victorialogs_select_password") == "vls-test-value"

      # Names only, never a value, in the report or in plaintext config.
      for value <- Map.values(@env), String.length(value) > 12, value =~ "test-value" do
        refute inspect(report) =~ value
        refute inspect(project.config) =~ value
      end

      assert report.missing == []
      assert "FC_HOST_SERVER1" in report.dropped
      assert "PEER_SERVER_IP" in report.dropped
      assert "FC_DEFAULT_HOST" in report.dropped

      # The generated env now carries what the control plane needs to boot.
      env = EnvBuilder.build_map(project, "server2")
      assert env["DATABASE_URL"] =~ "p%2Fw%2Bd%3D"
      assert env["PHX_HOST"] == "ops.example.org"
      assert env["CLOAK_KEYS"] == "cloak-test-value"
      assert env["RELEASE_COOKIE"] == "cookie-test-value"
      assert env["ACME_EMAIL"] == "certs@example.net"

      # Safe to repeat.
      assert {:ok, %{missing: []}} = prepare()
    end

    test "never overwrites a secret that already holds a different value" do
      :ok =
        Secret.set_secret("ops_center", "secret_key_base", "something-else", "older", authorize?: false)

      assert {:error, message} = prepare()
      assert message =~ "ops_center/secret_key_base"
      refute message =~ "skb-test-value"
      assert stored("ops_center", "secret_key_base") == "something-else"
    end

    test "refuses once the control plane is no longer paused", %{project: project} do
      {:ok, _} = prepare()

      project
      |> intent()
      |> Ash.Changeset.for_update(:update, %{paused: false}, authorize?: false)
      |> Ash.update!()

      assert {:error, "the control plane is already managed by the reconciler"} = prepare()
    end
  end

  describe "adopt_control_plane/1" do
    test "hands the control plane to the reconciler with a version change", %{project: project} do
      {:ok, _} = prepare()
      running_replicas(project, @running)
      built(project, @next)

      assert {:ok, _} = adopt()

      assert %{
               paused: false,
               desired_version: @next,
               source_ref: @ref,
               replica_servers: ["server1", "server2"]
             } =
               intent(project)

      # Safe to repeat.
      assert {:ok, _} = adopt()
    end

    test "refuses a config-only takeover of the running VMs", %{project: project} do
      {:ok, _} = prepare()
      running_replicas(project, @running)
      built(project, @running)

      assert {:error, message} = adopt(artifact_hash: @running)
      assert message =~ "version change"
      assert intent(project).paused
    end

    test "refuses without a replica row for every host, a ready build, or bound settings", %{
      project: project
    } do
      built(project, @next)
      assert {:error, "bind " <> _} = adopt()

      {:ok, _} = prepare()
      assert {:error, "no running control plane reported on server1" <> _} = adopt()

      running_replicas(project, @running)

      assert {:error, "no ready ops_center build " <> _} =
               adopt(artifact_hash: String.duplicate("d", 64))

      assert intent(project).paused
    end
  end
end

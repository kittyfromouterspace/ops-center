defmodule OpsCenter.ControlPlane.EnvBuilderGrantAuthTest do
  @moduledoc """
  B-1452 slice 3 — flag-gated guest grant issuance in EnvBuilder.

  The gate is per-project config (`"CAPABILITY_GRANTS" => "enabled"`).
  Flag OFF must be BYTE-IDENTICAL to the pre-slice-3 map (B-815: any
  env-output change silently schedules a fleet-wide config-hash restart
  wave — the flag-off path may not move a single byte). Flag ON swaps
  HEARTBEAT_TOKEN for a per-(project, server, placement) capability
  grant (the in-VM HeartbeatSender reads HEARTBEAT_TOKEN, so the heartbeat
  path becomes subject-bound with no guest-side change) and, since B-3266
  step 2, leaves the shared INTERNAL_API_TOKEN out without moving the hash.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.CapabilityGrant
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    prev = System.get_env("INTERNAL_API_TOKEN")
    System.delete_env("INTERNAL_API_TOKEN")
    System.delete_env("HEARTBEAT_TOKEN")

    on_exit(fn ->
      if is_nil(prev) do
        System.delete_env("INTERNAL_API_TOKEN")
      else
        System.put_env("INTERNAL_API_TOKEN", prev)
      end
    end)

    server_name = "grant-srv-#{System.unique_integer([:positive])}"
    Factory.create!(:server, %{name: server_name})

    %{server_name: server_name}
  end

  # Pre-B-4841 installs: grants only for projects that opt in.
  defp legacy_default do
    prev = Application.get_env(:ops_center, :capability_grants_default)
    Application.put_env(:ops_center, :capability_grants_default, :disabled)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :capability_grants_default),
        else: Application.put_env(:ops_center, :capability_grants_default, prev)
    end)
  end

  defp flag_project(server_name, flagged?) do
    config = if flagged?, do: %{"CAPABILITY_GRANTS" => "enabled"}, else: %{}

    Factory.create!(:project, %{
      slug: "gr-#{System.unique_integer([:positive])}",
      port: 4000,
      network_id: nil,
      target_servers: [server_name],
      config: config
    })
  end

  describe "flag OFF (legacy per-project opt-in install)" do
    test "byte-identical map: no grant token, no grant rows", %{server_name: server_name} do
      legacy_default()
      project = flag_project(server_name, false)

      env = EnvBuilder.build_map(project, server_name)

      refute Map.has_key?(env, "HEARTBEAT_TOKEN")
      refute Map.has_key?(env, "INTERNAL_API_TOKEN")
      assert env["HEARTBEAT_ENDPOINT"] == "https://ops-center.example.org/api/internal/heartbeat"
      assert env["HEARTBEAT_PROJECT_SLUG"] == project.slug

      assert CapabilityGrant |> Ash.Query.filter(true) |> Ash.read!(authorize?: false) == []

      platform = EnvBuilder.platform_env_map(project, server_name)
      refute Map.has_key?(platform, "HEARTBEAT_TOKEN")
    end
  end

  describe "shared bearer omission (B-3266)" do
    defp project_with(server_name, config, slug \\ nil) do
      Factory.create!(:project, %{
        slug: slug || "gr-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    defp shared_bearer do
      shared = "shared-bearer-#{System.unique_integer()}"
      System.put_env("INTERNAL_API_TOKEN", shared)
      shared
    end

    test "with grants on, the shared bearer leaves the env and the heartbeat keeps its grant",
         %{server_name: server_name} do
      shared = shared_bearer()

      for config <- [%{}, %{"INTERNAL_API_TOKEN_ENV" => "omit"}] do
        project = project_with(server_name, Map.put(config, "CAPABILITY_GRANTS", "enabled"))

        for env <- [
              EnvBuilder.build_map(project, server_name),
              EnvBuilder.platform_env_map(project, server_name)
            ] do
          refute Map.has_key?(env, "INTERNAL_API_TOKEN")
          refute shared in Map.values(env)

          assert match?(
                   {:ok, %CapabilityGrant{}},
                   CapabilityGrants.verify(env["HEARTBEAT_TOKEN"])
                 )
        end
      end
    end

    test "ops_center itself, and INTERNAL_API_TOKEN_ENV=keep, keep the shared bearer",
         %{server_name: server_name} do
      shared = shared_bearer()

      for project <- [
            project_with(server_name, %{"CAPABILITY_GRANTS" => "enabled"}, "ops_center"),
            project_with(server_name, %{
              "CAPABILITY_GRANTS" => "enabled",
              "INTERNAL_API_TOKEN_ENV" => "keep"
            })
          ] do
        assert EnvBuilder.build_map(project, server_name)["INTERNAL_API_TOKEN"] == shared
        assert EnvBuilder.hash_stand_ins(project) == %{}
      end
    end

    test "the omission does not move desired_config_hash: it rides the next deploy",
         %{server_name: server_name} do
      shared = shared_bearer()
      omitted = project_with(server_name, %{"CAPABILITY_GRANTS" => "enabled"})

      kept =
        project_with(server_name, %{
          "CAPABILITY_GRANTS" => "enabled",
          "INTERNAL_API_TOKEN_ENV" => "keep"
        })

      {:ok, %{"platform_env" => omitted_env}} = ConfigHash.canonical(omitted)
      {:ok, %{"platform_env" => kept_env}} = ConfigHash.canonical(kept)

      # The hashed surface still carries the bearer the env file no longer does,
      # exactly as it did before B-3266 step 2 (a hash move = a restart wave).
      assert omitted_env[server_name]["INTERNAL_API_TOKEN"] == shared
      assert Map.keys(omitted_env[server_name]) == Map.keys(kept_env[server_name])
    end

    test "without grants nothing is omitted: the shared bearer is the heartbeat credential",
         %{server_name: server_name} do
      legacy_default()
      shared = shared_bearer()

      flagged = project_with(server_name, %{"INTERNAL_API_TOKEN_ENV" => "omit"})
      plain = project_with(server_name, %{})

      tokens =
        &Map.take(EnvBuilder.build_map(&1, server_name), ["HEARTBEAT_TOKEN", "INTERNAL_API_TOKEN"])

      assert tokens.(flagged) == tokens.(plain)
      assert tokens.(flagged) == %{"HEARTBEAT_TOKEN" => shared, "INTERNAL_API_TOKEN" => shared}
      assert EnvBuilder.hash_stand_ins(plain) == %{}
    end
  end

  describe "install default (B-4841)" do
    setup do
      prev = Application.get_env(:ops_center, :capability_grants_default)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:ops_center, :capability_grants_default),
          else: Application.put_env(:ops_center, :capability_grants_default, prev)
      end)

      shared = "shared-bearer-#{System.unique_integer()}"
      System.put_env("INTERNAL_API_TOKEN", shared)
      %{shared: shared}
    end

    defp unflagged(server_name, config \\ %{}) do
      Factory.create!(:project, %{
        slug: "gd-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    test "with no install setting, a project without the flag gets grants and never the shared bearer",
         %{server_name: server_name, shared: shared} do
      Application.delete_env(:ops_center, :capability_grants_default)
      project = unflagged(server_name)

      env = EnvBuilder.build_map(project, server_name)

      refute Map.has_key?(env, "INTERNAL_API_TOKEN")
      refute shared in Map.values(env)
      assert {:ok, %CapabilityGrant{}} = CapabilityGrants.verify(env["HEARTBEAT_TOKEN"])
    end

    test "capability_grants_default :disabled keeps the per-project opt-in (legacy installs)",
         %{server_name: server_name, shared: shared} do
      Application.put_env(:ops_center, :capability_grants_default, :disabled)
      project = unflagged(server_name)

      assert Map.take(EnvBuilder.build_map(project, server_name), [
               "HEARTBEAT_TOKEN",
               "INTERNAL_API_TOKEN"
             ]) ==
               %{"HEARTBEAT_TOKEN" => shared, "INTERNAL_API_TOKEN" => shared}
    end

    test "a project can still opt out explicitly with CAPABILITY_GRANTS=disabled",
         %{server_name: server_name, shared: shared} do
      Application.delete_env(:ops_center, :capability_grants_default)
      project = unflagged(server_name, %{"CAPABILITY_GRANTS" => "disabled"})

      assert EnvBuilder.build_map(project, server_name)["INTERNAL_API_TOKEN"] == shared
    end
  end

  describe "flag ON" do
    test "HEARTBEAT_TOKEN is a verifiable grant scoped to (project, server, default placement)",
         %{
           server_name: server_name
         } do
      project = flag_project(server_name, true)

      env = EnvBuilder.build_map(project, server_name)

      assert {:ok, grant} = CapabilityGrants.verify(env["HEARTBEAT_TOKEN"])
      assert grant.grant_type == :runtime_heartbeat
      assert grant.slug == project.slug
      assert grant.server_name == server_name
      assert is_nil(grant.placement_name)
      assert :heartbeat_write in grant.capabilities

      refute Map.has_key?(env, "INTERNAL_API_TOKEN"),
             "no shared bearer configured in this test; none may be invented"
    end

    test "a non-default placement gets its own grant", %{server_name: server_name} do
      project = flag_project(server_name, true)

      env = EnvBuilder.build_map(project, server_name, placement_name: "ingest")

      assert {:ok, grant} = CapabilityGrants.verify(env["HEARTBEAT_TOKEN"])
      assert grant.placement_name == "ingest"
      assert grant.slug == project.slug
    end

    test "re-renders are idempotent: same token, one active grant per subject", %{
      server_name: server_name
    } do
      project = flag_project(server_name, true)

      env1 = EnvBuilder.build_map(project, server_name)
      env2 = EnvBuilder.build_map(project, server_name)

      assert env1["HEARTBEAT_TOKEN"] == env2["HEARTBEAT_TOKEN"]

      active =
        CapabilityGrant
        |> Ash.Query.filter(slug == ^project.slug and server_name == ^server_name)
        |> Ash.read!(authorize?: false)

      assert length(active) == 1
    end

    test "HEARTBEAT_TOKEN becomes the grant and the shared bearer leaves the env (B-3266 default)",
         %{
           server_name: server_name
         } do
      project = flag_project(server_name, true)
      shared = "shared-bearer-#{System.unique_integer()}"
      System.put_env("INTERNAL_API_TOKEN", shared)

      env = EnvBuilder.build_map(project, server_name)

      refute Map.has_key?(env, "INTERNAL_API_TOKEN")
      refute shared in Map.values(env)
      assert match?({:ok, %CapabilityGrant{}}, CapabilityGrants.verify(env["HEARTBEAT_TOKEN"]))
    end

    test "platform_env_map (the B-016 hash surface) carries the same default-placement grant", %{
      server_name: server_name
    } do
      project = flag_project(server_name, true)

      platform = EnvBuilder.platform_env_map(project, server_name)
      build = EnvBuilder.build_map(project, server_name)

      assert platform["HEARTBEAT_TOKEN"] == build["HEARTBEAT_TOKEN"]
    end

    test "revoking the grant re-issues a fresh one on the next render (rotation frees the seat)",
         %{
           server_name: server_name
         } do
      project = flag_project(server_name, true)

      env1 = EnvBuilder.build_map(project, server_name)
      {:ok, grant} = CapabilityGrants.verify(env1["HEARTBEAT_TOKEN"])
      :ok = CapabilityGrants.revoke(grant)

      env2 = EnvBuilder.build_map(project, server_name)

      refute env2["HEARTBEAT_TOKEN"] == env1["HEARTBEAT_TOKEN"]
      assert match?({:ok, %CapabilityGrant{}}, CapabilityGrants.verify(env2["HEARTBEAT_TOKEN"]))

      active =
        CapabilityGrant
        |> Ash.Query.filter(slug == ^project.slug and server_name == ^server_name and status == :active)
        |> Ash.read!(authorize?: false)

      assert length(active) == 1
    end
  end

  describe "B-2321: OPS_CENTER_STEP_TIMINGS_TOKEN (GATE_TIMINGS opt-in)" do
    defp gate_project(server_name, config) do
      Factory.create!(:project, %{
        slug: "gt-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    test "flag off: no token, no grant row", %{server_name: server_name} do
      project = gate_project(server_name, %{})

      refute Map.has_key?(
               EnvBuilder.build_map(project, server_name),
               "OPS_CENTER_STEP_TIMINGS_TOKEN"
             )

      refute Map.has_key?(
               EnvBuilder.platform_env_map(project, server_name),
               "OPS_CENTER_STEP_TIMINGS_TOKEN"
             )

      assert CapabilityGrant
             |> Ash.Query.filter(grant_type == :gate_runner)
             |> Ash.read!(authorize?: false) == []
    end

    test "flag on: a gate_runner grant, stable across renders", %{server_name: server_name} do
      project = gate_project(server_name, %{"GATE_TIMINGS" => "enabled"})

      token = EnvBuilder.build_map(project, server_name)["OPS_CENTER_STEP_TIMINGS_TOKEN"]
      assert is_binary(token)

      assert {:ok, grant} = CapabilityGrants.verify(token)
      assert grant.grant_type == :gate_runner
      assert grant.slug == project.slug
      assert :record_step_timings in grant.capabilities
      assert :read_step_timings in grant.capabilities

      assert EnvBuilder.build_map(project, server_name)["OPS_CENTER_STEP_TIMINGS_TOKEN"] == token

      assert EnvBuilder.platform_env_map(project, server_name)["OPS_CENTER_STEP_TIMINGS_TOKEN"] ==
               token
    end
  end

  describe "B-1971: OPS_CENTER_DOMAINS_TOKEN (DOMAIN_ONBOARDING opt-in)" do
    defp domains_project(server_name, config) do
      Factory.create!(:project, %{
        slug: "dom-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    test "flag off: no token, no grant row", %{server_name: server_name} do
      project = domains_project(server_name, %{})

      refute Map.has_key?(EnvBuilder.build_map(project, server_name), "OPS_CENTER_DOMAINS_TOKEN")

      refute Map.has_key?(
               EnvBuilder.platform_env_map(project, server_name),
               "OPS_CENTER_DOMAINS_TOKEN"
             )

      assert CapabilityGrant
             |> Ash.Query.filter(grant_type == :project_domains)
             |> Ash.read!(authorize?: false) == []
    end

    test "flag on: a verifiable grant scoped to the project, stable across renders", %{
      server_name: server_name
    } do
      project = domains_project(server_name, %{"DOMAIN_ONBOARDING" => "enabled"})

      token = EnvBuilder.build_map(project, server_name)["OPS_CENTER_DOMAINS_TOKEN"]
      assert is_binary(token)

      assert {:ok, grant} = CapabilityGrants.verify(token)
      assert grant.grant_type == :project_domains
      assert grant.slug == project.slug
      assert :domains_write in grant.capabilities

      # A re-render must not rotate the credential (that would restart the VM).
      assert EnvBuilder.build_map(project, server_name)["OPS_CENTER_DOMAINS_TOKEN"] == token

      assert EnvBuilder.platform_env_map(project, server_name)["OPS_CENTER_DOMAINS_TOKEN"] ==
               token
    end
  end

  describe "B-1452: OPS_CENTER_SSH_CERT_TOKEN (SSH_CERT_MINT opt-in)" do
    defp cert_project(server_name, config) do
      Factory.create!(:project, %{
        slug: "sc-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    test "flag off: no token, no grant row", %{server_name: server_name} do
      project = cert_project(server_name, %{})

      refute Map.has_key?(EnvBuilder.build_map(project, server_name), "OPS_CENTER_SSH_CERT_TOKEN")

      refute Map.has_key?(
               EnvBuilder.platform_env_map(project, server_name),
               "OPS_CENTER_SSH_CERT_TOKEN"
             )

      assert CapabilityGrant
             |> Ash.Query.filter(grant_type == :ssh_cert_minter)
             |> Ash.read!(authorize?: false) == []
    end

    test "flag on: an ssh_cert_minter grant, stable across renders", %{server_name: server_name} do
      project = cert_project(server_name, %{"SSH_CERT_MINT" => "enabled"})

      token = EnvBuilder.build_map(project, server_name)["OPS_CENTER_SSH_CERT_TOKEN"]
      assert is_binary(token)

      assert {:ok, grant} = CapabilityGrants.verify(token)
      assert grant.grant_type == :ssh_cert_minter
      assert grant.slug == project.slug
      assert grant.capabilities == [:mint_ssh_cert]

      assert EnvBuilder.build_map(project, server_name)["OPS_CENTER_SSH_CERT_TOKEN"] == token

      assert EnvBuilder.platform_env_map(project, server_name)["OPS_CENTER_SSH_CERT_TOKEN"] ==
               token
    end
  end

  describe "B-54: OPS_CENTER_GITHUB_TOKEN_GRANT (GITHUB_MINT opt-in, B-5306)" do
    defp gh_project(server_name, config) do
      Factory.create!(:project, %{
        slug: "gh-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    test "flag off: no token, no grant row", %{server_name: server_name} do
      project = gh_project(server_name, %{})

      refute Map.has_key?(
               EnvBuilder.build_map(project, server_name),
               "OPS_CENTER_GITHUB_TOKEN_GRANT"
             )

      assert CapabilityGrant
             |> Ash.Query.filter(grant_type == :github_token_minter)
             |> Ash.read!(authorize?: false) == []
    end

    test "flag on: a github_token_minter grant, stable across renders", %{
      server_name: server_name
    } do
      project = gh_project(server_name, %{"GITHUB_MINT" => "enabled"})

      token = EnvBuilder.build_map(project, server_name)["OPS_CENTER_GITHUB_TOKEN_GRANT"]
      assert is_binary(token)

      assert {:ok, grant} = CapabilityGrants.verify(token)
      assert grant.grant_type == :github_token_minter
      assert grant.slug == project.slug
      assert grant.capabilities == [:mint_github_token]

      assert EnvBuilder.build_map(project, server_name)["OPS_CENTER_GITHUB_TOKEN_GRANT"] == token

      assert EnvBuilder.platform_env_map(project, server_name)["OPS_CENTER_GITHUB_TOKEN_GRANT"] ==
               token
    end

    test "B-5306: the v1.1.38 name GITHUB_TOKEN_MINT still turns the grant on", %{
      server_name: server_name
    } do
      project = gh_project(server_name, %{"GITHUB_TOKEN_MINT" => "enabled"})

      assert is_binary(EnvBuilder.build_map(project, server_name)["OPS_CENTER_GITHUB_TOKEN_GRANT"])
    end

    test "B-5306: any other value leaves it off", %{server_name: server_name} do
      project = gh_project(server_name, %{"GITHUB_MINT" => "true"})

      refute Map.has_key?(
               EnvBuilder.build_map(project, server_name),
               "OPS_CENTER_GITHUB_TOKEN_GRANT"
             )
    end
  end

  describe "B-1452: OPS_CENTER_BUILD_TOKEN (BUILD_WORKER opt-in)" do
    defp bw_project(server_name, config) do
      Factory.create!(:project, %{
        slug: "bw-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: [server_name],
        config: config
      })
    end

    test "flag off: no token", %{server_name: server_name} do
      project = bw_project(server_name, %{})
      refute Map.has_key?(EnvBuilder.build_map(project, server_name), "OPS_CENTER_BUILD_TOKEN")
    end

    test "flag on: a build_worker grant with :build_write, stable across renders", %{
      server_name: server_name
    } do
      project = bw_project(server_name, %{"BUILD_WORKER" => "enabled"})

      token = EnvBuilder.build_map(project, server_name)["OPS_CENTER_BUILD_TOKEN"]
      assert {:ok, grant} = CapabilityGrants.verify(token)
      assert grant.grant_type == :build_worker
      assert grant.capabilities == [:build_write]
      assert EnvBuilder.platform_env_map(project, server_name)["OPS_CENTER_BUILD_TOKEN"] == token
    end
  end
end

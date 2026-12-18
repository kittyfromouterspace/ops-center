defmodule OpsCenter.ControlPlane.PlacementsTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Factory

  defp slug, do: "p-#{System.unique_integer([:positive])}"

  defp place!(attrs), do: Placement.upsert!(attrs, authorize?: false)

  describe "http_serving?/3 (B-409 HAProxy gating)" do
    test "no placement → falls back to the Project's health_check_strategy" do
      http = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})
      hb = Factory.create!(:project, %{slug: slug(), health_check_strategy: :heartbeat})

      assert Placements.http_serving?(http, "server4", "default")
      refute Placements.http_serving?(hb, "server4", "default")
    end

    test "a co-located http-less placement is excluded even under an :http Project" do
      # The B-397 cutover shape: one :http project (web serves) with an ingest
      # placement that overrides to :heartbeat → no HAProxy backend for ingest.
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})

      place!(%{project_id: project.id, server_name: "server4", name: "web", role: "web"})

      place!(%{
        project_id: project.id,
        server_name: "server4",
        name: "ingest",
        role: "ingest",
        health_check_strategy: :heartbeat
      })

      assert Placements.http_serving?(project, "server4", "web"),
             "the web placement serves HTTP (inherits the project's :http)"

      refute Placements.http_serving?(project, "server4", "ingest"),
             "the co-located ingest placement overrides to :heartbeat → no backend"
    end
  end

  describe "effective_project/3 (B-397 fold: placement strategy overlay)" do
    test "nil project → nil" do
      assert Placements.effective_project(nil, "server4", "ingest") == nil
    end

    test "no placement → project returned unchanged" do
      http = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})

      assert Placements.effective_project(http, "server4", "default").health_check_strategy ==
               :http
    end

    test "a co-located http-less placement overlays :heartbeat onto an :http Project" do
      project = Factory.create!(:project, %{slug: slug(), health_check_strategy: :http})
      place!(%{project_id: project.id, server_name: "server4", name: "web", role: "web"})

      place!(%{
        project_id: project.id,
        server_name: "server4",
        name: "ingest",
        role: "ingest",
        health_check_strategy: :heartbeat
      })

      assert Placements.effective_project(project, "server4", "web").health_check_strategy ==
               :http,
             "the web placement inherits the project's :http"

      assert Placements.effective_project(project, "server4", "ingest").health_check_strategy ==
               :heartbeat,
             "the ingest placement overrides to :heartbeat"
    end

    test "the overlay preserves every other project field (only health_check_strategy changes)" do
      project =
        Factory.create!(:project, %{slug: slug(), health_check_strategy: :http, memory_mb: 4096})

      place!(%{
        project_id: project.id,
        server_name: "server6",
        name: "build",
        role: "build",
        health_check_strategy: :heartbeat
      })

      eff = Placements.effective_project(project, "server6", "build")
      assert eff.health_check_strategy == :heartbeat
      assert eff.id == project.id
      assert eff.slug == project.slug
      assert eff.memory_mb == project.memory_mb
    end
  end

  describe "resources/2 (B-395)" do
    test "no placement → full Project fallback" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          cpu_units: 2,
          memory_mb: 4096,
          disk_size_mb: 8192
        })

      res = Placements.resources(project, "server4")
      assert res == %{cpu_units: 2, memory_mb: 4096, disk_size_mb: 8192, sidecar_path: nil}
    end

    test "placement overrides win; nil fields fall back to Project" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          cpu_units: 2,
          memory_mb: 4096,
          disk_size_mb: 8192
        })

      place!(%{
        project_id: project.id,
        server_name: "server6",
        name: "build",
        cpu_units: 4,
        sidecar_path: "/dev/zvol/rpool/scratch/x"
      })

      res = Placements.resources(project, "server6", "build")
      assert res.cpu_units == 4
      assert res.sidecar_path == "/dev/zvol/rpool/scratch/x"
      # memory/disk not set on the placement → Project fallback
      assert res.memory_mb == 4096
      assert res.disk_size_mb == 8192

      # a server with no placement is unaffected
      assert Placements.resources(project, "server4", "build").cpu_units == 2
    end
  end

  describe "version/4 (B-396/B-410)" do
    test "no placement → ProjectIntent pin" do
      project = Factory.create!(:project, %{slug: slug()})
      intent = %{desired_version: "abc", version_pinned: true}

      assert Placements.version(project, "server4", "default", intent) == %{
               desired_version: "abc",
               version_pinned: true
             }
    end

    test "placement pin overrides intent; nil desired_version falls back to rolling" do
      project = Factory.create!(:project, %{slug: slug()})
      intent = %{desired_version: "rolling", version_pinned: false}

      place!(%{
        project_id: project.id,
        server_name: "server6",
        name: "build",
        desired_version: "pinned_hash",
        version_pinned: true
      })

      res = Placements.version(project, "server6", "build", intent)
      assert res.desired_version == "pinned_hash"
      assert res.version_pinned == true

      # a placement that pins nothing still rides the intent's rolling version
      place!(%{
        project_id: project.id,
        server_name: "server5",
        name: "web",
        version_pinned: false
      })

      assert Placements.version(project, "server5", "web", intent).desired_version == "rolling"
    end
  end

  describe "effective_intent/4 (B-396/B-410)" do
    test "nil project or nil intent → intent returned unchanged" do
      intent = %{project_id: "x", desired_version: "abc", version_pinned: true}
      assert Placements.effective_intent(nil, "server4", "default", intent) == intent
      assert Placements.effective_intent(%{id: "y"}, "server4", "default", nil) == nil
    end

    test "no placement → byte-identical to the input intent" do
      project = Factory.create!(:project, %{slug: slug()})
      intent = %{project_id: project.id, desired_version: "rolling", version_pinned: false}

      assert Placements.effective_intent(project, "server4", "default", intent) == intent
    end

    test "mirroring placement → byte-identical to the input intent" do
      project = Factory.create!(:project, %{slug: slug()})
      intent = %{project_id: project.id, desired_version: "rolling", version_pinned: false}

      # backfill shape: a placement that pins nothing rides the rolling version
      place!(%{
        project_id: project.id,
        server_name: "server5",
        name: "web",
        version_pinned: false
      })

      assert Placements.effective_intent(project, "server5", "web", intent) == intent
    end

    test "pinning placement overlays its own desired_version/version_pinned" do
      project = Factory.create!(:project, %{slug: slug()})
      intent = %{project_id: project.id, desired_version: "rolling", version_pinned: false}

      place!(%{
        project_id: project.id,
        server_name: "server6",
        name: "build",
        desired_version: "pinned_hash",
        version_pinned: true
      })

      eff = Placements.effective_intent(project, "server6", "build", intent)
      assert eff.desired_version == "pinned_hash"
      assert eff.version_pinned == true
      # other intent fields are preserved untouched
      assert eff.project_id == project.id
    end
  end

  describe "env_overlay/2 (B-402)" do
    test "empty when no placement (byte-identical env)" do
      project = Factory.create!(:project, %{slug: slug()})
      assert Placements.env_overlay(project, "server4") == %{}
    end

    test "emits APP_ROLE/CAPS + config; omits APP_CAPS when caps nil" do
      project = Factory.create!(:project, %{slug: slug()})

      place!(%{
        project_id: project.id,
        server_name: "server6",
        name: "build",
        role: "build",
        caps: ["index"],
        config: %{"FOO" => "bar"}
      })

      overlay = Placements.env_overlay(project, "server6", "build")
      assert overlay["APP_ROLE"] == "build"
      assert overlay["APP_CAPS"] == "index"
      assert overlay["FOO"] == "bar"
      # B-409: a non-default placement also emits PLACEMENT_NAME for the pump.
      assert overlay["PLACEMENT_NAME"] == "build"

      place!(%{project_id: project.id, server_name: "server5", name: "web", role: "web"})
      web = Placements.env_overlay(project, "server5", "web")
      assert web["APP_ROLE"] == "web"
      refute Map.has_key?(web, "APP_CAPS")
      assert web["PLACEMENT_NAME"] == "web"
    end

    test "the default placement emits no PLACEMENT_NAME (byte-identical)" do
      project = Factory.create!(:project, %{slug: slug()})
      place!(%{project_id: project.id, server_name: "server4", name: "default", role: nil})
      assert Placements.env_overlay(project, "server4", "default") == %{}
    end
  end

  describe "resources/3 sidecar resolution (B-872: the co-mount regression)" do
    # The bug: `FuseboxActuator.swap_deploy_opts/4` asked
    # `recreate_swap?(project)` while `deploy_opts/6` attached the drive from
    # `Placements.resources/3`. For a project that declares its sidecars per
    # COMPOSITION ENTRY — example_app's ingest/build/parse/compute, with a NULL
    # project-level sidecar_path — those disagree: the drive gets attached, the
    # stop-first serialization does not happen, and the old and new VM co-mount
    # one ext4 zvol from :swap_start_new until :swap_reap_old. That corrupted the
    # example_app ingest scratch on 2026-08-01.
    #
    # These pin the resolution the actuator must use.
    test "a placement's sidecar is resolved even when the PROJECT has none" do
      project = Factory.create!(:project, %{slug: slug(), sidecar_path: nil})

      place!(%{project_id: project.id, server_name: "server4", name: "web", role: "web"})

      place!(%{
        project_id: project.id,
        server_name: "server4",
        name: "ingest",
        role: "ingest",
        sidecar_path: "/dev/zvol/rpool/scratch/example_app_ingest"
      })

      assert Placements.resources(project, "server4", "ingest").sidecar_path ==
               "/dev/zvol/rpool/scratch/example_app_ingest",
             "the composed placement's sidecar must resolve — reading project.sidecar_path returns nil and skips serialization"

      assert Placements.resources(project, "server4", "web").sidecar_path == nil,
             "the co-located web placement has no sidecar and must still blue-green"
    end

    test "the project-level sidecar still resolves when no placement overrides it" do
      # build_agent's shape — must not regress while fixing the composed one.
      project =
        Factory.create!(:project, %{slug: slug(), sidecar_path: "/var/lib/build_agent/cache.ext4"})

      assert Placements.resources(project, "server4", "default").sidecar_path ==
               "/var/lib/build_agent/cache.ext4"
    end

    test "a placement sidecar wins over the project's" do
      project = Factory.create!(:project, %{slug: slug(), sidecar_path: "/project/level.ext4"})

      place!(%{
        project_id: project.id,
        server_name: "server6",
        name: "compute",
        role: "parse",
        sidecar_path: "/placement/level.ext4"
      })

      assert Placements.resources(project, "server6", "compute").sidecar_path ==
               "/placement/level.ext4"
    end
  end
end

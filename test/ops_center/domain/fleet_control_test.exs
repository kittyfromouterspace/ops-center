defmodule OpsCenter.Domain.FleetControlTest do
  @moduledoc """
  B-340: the admin-gated operator control-plane write surface (repin / pause /
  resume / recycle_vm) that replaces the dead-table start_vm/stop_vm/restart_vm
  tools and codifies the recurring manual leader-SQL ops.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory

  require Ash.Query

  @old_version String.duplicate("a", 64)
  @new_version String.duplicate("b", 64)

  setup do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user)
    project = Factory.create!(:project)

    intent =
      ProjectIntent
      |> Ash.Changeset.for_create(:create, %{
        project_id: project.id,
        desired_version: @old_version,
        # pinned so PromoteIntentOnReadyArtifact does not auto-advance our baseline
        version_pinned: true,
        paused: false
      })
      |> Ash.create!(authorize?: false)

    {:ok, admin: admin, user: user, project: project, intent: intent}
  end

  defp run(action, params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(action, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp replica(project, server, placement_name) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: placement_name,
        observed_version: String.duplicate("c", 64)
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp reload_intent(project_id) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.read_one!(authorize?: false)
  end

  describe "repin_project" do
    setup %{project: project} do
      artifact =
        BuildArtifact
        |> Ash.Changeset.for_create(:create, %{
          project_id: project.id,
          artifact_hash: @new_version,
          source_ref: String.duplicate("c", 40),
          status: :ready,
          artifact_kind: :tarball
        })
        |> Ash.create!(authorize?: false)

      {:ok, artifact: artifact}
    end

    test "advances desired_version to a ready artifact by prefix (admin)", %{
      admin: admin,
      project: project,
      artifact: artifact
    } do
      assert {:ok, msg} =
               run(
                 :repin_project,
                 %{project: project.slug, version: String.slice(@new_version, 0, 12)},
                 admin
               )

      assert msg =~ "repinned"

      intent = reload_intent(project.id)
      assert intent.desired_version == @new_version
      assert intent.source_ref == artifact.source_ref
    end

    test "errors when no ready artifact matches the version", %{admin: admin, project: project} do
      assert {:error, _} =
               run(:repin_project, %{project: project.slug, version: "doesnotexist"}, admin)

      assert reload_intent(project.id).desired_version == @old_version
    end

    test "is forbidden for a non-admin actor", %{user: user, project: project} do
      assert {:error, %Forbidden{}} =
               run(
                 :repin_project,
                 %{project: project.slug, version: String.slice(@new_version, 0, 12)},
                 user
               )
    end

    test "errors for an unknown project slug", %{admin: admin} do
      assert {:error, _} = run(:repin_project, %{project: "nope", version: @new_version}, admin)
    end
  end

  describe "pause_project / resume_project" do
    test "toggles the reconciler pause flag (admin)", %{admin: admin, project: project} do
      assert {:ok, msg} = run(:pause_project, %{project: project.slug}, admin)
      assert msg =~ "paused"
      assert reload_intent(project.id).paused == true

      assert {:ok, msg} = run(:resume_project, %{project: project.slug}, admin)
      assert msg =~ "resumed"
      assert reload_intent(project.id).paused == false
    end

    test "is forbidden for a non-admin actor", %{user: user, project: project} do
      assert {:error, %Forbidden{}} =
               run(:pause_project, %{project: project.slug}, user)

      assert reload_intent(project.id).paused == false
    end
  end

  describe "reevaluate" do
    test "returns an error (never crashes/times out) when no loop runs on this node (admin)", %{
      admin: admin
    } do
      # The reconciler Loop is not started in test (start_reconciler_loop: false).
      # The action must dispatch asynchronously and degrade gracefully — the old
      # synchronous GenServer.call would exit :timeout here (the prod 500).
      assert {:error, error} = run(:reevaluate, %{}, admin)
      assert Exception.message(error) =~ "reconciler loop"
    end

    test "is forbidden for a non-admin actor", %{user: user} do
      assert {:error, %Forbidden{}} = run(:reevaluate, %{}, user)
    end
  end

  describe "recycle_vm" do
    test "errors when no running VM is recorded for the (project, server)", %{
      admin: admin,
      project: project
    } do
      server = Factory.create!(:server)

      assert {:error, error} =
               run(:recycle_vm, %{project: project.slug, server: server.name}, admin)

      assert Exception.message(error) =~ "no running VM"
    end

    test "is forbidden for a non-admin actor", %{user: user, project: project} do
      server = Factory.create!(:server)

      assert {:error, %Forbidden{}} =
               run(:recycle_vm, %{project: project.slug, server: server.name}, user)
    end

    # B-1870: the pre-fix recycle stopped the DEFAULT vm name regardless of
    # which placement actually ran there — a silent no-op for every named
    # placement. Resolution is now explicit.
    test "refuses with the candidate list when several placements run on the server (B-1870)",
         %{admin: admin, project: project} do
      server = Factory.create!(:server)
      replica(project, server, "default")
      replica(project, server, "compute")

      assert {:error, error} =
               run(:recycle_vm, %{project: project.slug, server: server.name}, admin)

      message = Exception.message(error)
      assert message =~ "several placements"
      assert message =~ "compute"
      assert message =~ "default"
    end

    test "a single named placement resolves without disambiguation (B-1870)",
         %{admin: admin, project: project} do
      server = Factory.create!(:server)
      replica(project, server, "compute")

      # Resolution succeeds; the failure is the factory server's unresolvable
      # fusebox node ("server-N" is not a serverN topology name) — NOT a
      # resolution error.
      assert {:error, error} =
               run(:recycle_vm, %{project: project.slug, server: server.name}, admin)

      assert Exception.message(error) =~ "unknown_server"
    end

    test "recycles the requested placement when several run on the server (B-1870)",
         %{admin: admin, project: project} do
      server = Factory.create!(:server)
      replica(project, server, "default")
      replica(project, server, "compute")

      assert {:error, error} =
               run(
                 :recycle_vm,
                 %{project: project.slug, server: server.name, placement: "compute"},
                 admin
               )

      assert Exception.message(error) =~ "unknown_server"
    end

    test "errors naming what exists when the requested placement is absent (B-1870)",
         %{admin: admin, project: project} do
      server = Factory.create!(:server)
      replica(project, server, "compute")

      assert {:error, error} =
               run(
                 :recycle_vm,
                 %{project: project.slug, server: server.name, placement: "ingest"},
                 admin
               )

      message = Exception.message(error)
      assert message =~ ~s(no placement "ingest")
      assert message =~ "compute"
    end
  end

  # B-1883: 2026-10-10 an MCP recycle_vm stopped other_app's healthy,
  # serving server5 VM while server4 swapped; the rolling gate and the HAProxy
  # swing gate then waited on each other with production on one VM.
  describe "recycle_vm serving-continuity fence (B-1883)" do
    setup %{project: project} do
      here = Factory.create!(:server)
      peer = Factory.create!(:server)
      {:ok, here: here, peer: peer, slug: project.slug}
    end

    defp live_replica(project, server, health, heartbeat_age_s \\ 10) do
      ReplicaState
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          observed_version: @old_version,
          health: health,
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -heartbeat_age_s)
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    defp open_swap(project, server) do
      OpsCenter.Domain.SwapAttempt
      |> Ash.Changeset.for_create(
        :start,
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          target_version: @new_version,
          previous_version: @old_version
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    defp recycle(admin, slug, server, extra \\ %{}) do
      run(:recycle_vm, Map.merge(%{project: slug, server: server.name}, extra), admin)
    end

    test "refuses a HEALTHY VM while a peer's swap is in flight", ctx do
      live_replica(ctx.project, ctx.here, :ok)
      live_replica(ctx.project, ctx.peer, :ok)
      open_swap(ctx.project, ctx.peer)

      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here)
      message = Exception.message(error)
      # (Exception.message carries the stacktrace — and with it the test name —
      # so assert on refusal-only phrasing, never words the test name contains.)
      refute message =~ "unknown_server"
      assert message =~ "the VM is healthy and a swap is in flight ("
      assert message =~ ctx.peer.name
      assert message =~ "pass force: true"
    end

    test "refuses the only healthy replica of a multi-server project", ctx do
      live_replica(ctx.project, ctx.here, :ok)
      live_replica(ctx.project, ctx.peer, :down)

      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here)
      refute Exception.message(error) =~ "unknown_server"
      assert Exception.message(error) =~ "no other server is serving this placement"
    end

    test "a peer with a STALE heartbeat does not count as serving", ctx do
      live_replica(ctx.project, ctx.here, :ok)
      live_replica(ctx.project, ctx.peer, :ok, 3600)

      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here)
      refute Exception.message(error) =~ "unknown_server"
      assert Exception.message(error) =~ "no other server is serving this placement"
    end

    test "passes with a healthy peer and no swap in flight", ctx do
      live_replica(ctx.project, ctx.here, :ok)
      live_replica(ctx.project, ctx.peer, :ok)

      # Past the fence: fails only on the factory server's unresolvable node.
      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here)
      assert Exception.message(error) =~ "unknown_server"
    end

    test "never fences an UNHEALTHY VM — the stale/crash-loop recovery", ctx do
      live_replica(ctx.project, ctx.here, :down)
      live_replica(ctx.project, ctx.peer, :down)
      open_swap(ctx.project, ctx.peer)

      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here)
      assert Exception.message(error) =~ "unknown_server"
    end

    test "force: true overrides the fence", ctx do
      live_replica(ctx.project, ctx.here, :ok)
      open_swap(ctx.project, ctx.peer)

      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here, %{force: true})
      assert Exception.message(error) =~ "unknown_server"
    end

    test "a single-server project is not fenced by the peer check", ctx do
      live_replica(ctx.project, ctx.here, :ok)

      assert {:error, error} = recycle(ctx.admin, ctx.slug, ctx.here)
      assert Exception.message(error) =~ "unknown_server"
    end
  end

  defp reload_project(id), do: Ash.get!(OpsCenter.Domain.Project, id, authorize?: false)

  defp binding_for(slug, env_key) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^slug and env_var_name == ^env_key)
    |> Ash.read_one!(authorize?: false)
  end

  defp bindings_for(slug, env_key) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^slug and env_var_name == ^env_key)
    |> Ash.read!(authorize?: false)
  end

  describe "set_config_key (Tier 3 plaintext) + the secret guard" do
    test "sets a plaintext behaviour/toggle into Project.config (admin)", %{
      admin: admin,
      project: project
    } do
      assert {:ok, msg} =
               run(
                 :set_config_key,
                 %{project: project.slug, key: "APP_CAPS", value: "parse"},
                 admin
               )

      assert msg =~ "set APP_CAPS"
      assert reload_project(project.id).config["APP_CAPS"] == "parse"
    end

    test "REFUSES a secret-shaped KEY name → points at set_secret", %{
      admin: admin,
      project: project
    } do
      for key <- ~w(DB_PASSWORD POSTMARK_API_KEY SECRET_KEY_BASE LIVE_VIEW_SIGNING_SALT) do
        assert {:error, error} =
                 run(
                   :set_config_key,
                   %{project: project.slug, key: key, value: "whatever"},
                   admin
                 )

        assert Exception.message(error) =~ "set_secret"
      end

      refute reload_project(project.id).config["DB_PASSWORD"]
    end

    test "B-5306: the GitHub token toggle GITHUB_MINT is accepted and shown plainly", %{
      admin: admin,
      project: project
    } do
      assert {:ok, _} =
               run(
                 :set_config_key,
                 %{project: project.slug, key: "GITHUB_MINT", value: "enabled"},
                 admin
               )

      assert reload_project(project.id).config["GITHUB_MINT"] == "enabled"
      assert {:ok, env} = run(:get_env, %{project: project.slug}, admin)
      assert env =~ "GITHUB_MINT=enabled"

      # the rule itself is unchanged: the old name still reads as a secret
      assert {:error, _} =
               run(
                 :set_config_key,
                 %{project: project.slug, key: "GITHUB_TOKEN_MINT", value: "enabled"},
                 admin
               )
    end

    test "REFUSES a secret-shaped VALUE even with a benign key", %{admin: admin, project: project} do
      # high-entropy token, credentialed URL, PEM, JWT
      secrets = [
        # Assembled at runtime so no scanner-shaped literal sits in-tree
        # (GitHub push protection rejects contiguous sk_live_* literals).
        "sk_" <> "live_" <> "9fK2m8Qp4Xw7Rt1Yz6Bc3Nd5",
        # === B-389: env / config / secret-binding surface =========================
        "postgres://app:s3cr3tpw@db.internal:5432/app",
        "-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----",
        "eyJhbGciOiJIUzI1Ni01.eyJzdWIiOiIxMjM01.dBjftJeZ4CVPmB92K01"
      ]

      for value <- secrets do
        assert {:error, error} =
                 run(
                   :set_config_key,
                   %{project: project.slug, key: "SOME_VALUE", value: value},
                   admin
                 )

        assert Exception.message(error) =~ "SECRET"
      end
    end

    test "is forbidden for a non-admin actor", %{user: user, project: project} do
      assert {:error, %Forbidden{}} =
               run(
                 :set_config_key,
                 %{project: project.slug, key: "APP_CAPS", value: "parse"},
                 user
               )
    end
  end

  describe "set_secret (guidance + staged binding, NO value)" do
    test "the action has NO value parameter — a secret can never transit MCP" do
      arg_names =
        FleetControl
        |> Ash.Resource.Info.action(:stage_secret)
        |> Map.fetch!(:arguments)
        |> Enum.map(& &1.name)

      refute :value in arg_names
    end

    test "returns UI guidance + stages an INACTIVE bundle binding (admin)", %{
      admin: admin,
      project: project
    } do
      assert {:ok, guidance} =
               run(
                 :stage_secret,
                 %{
                   project: project.slug,
                   env_key: "POSTMARK_API_KEY",
                   secret_service: "email",
                   secret_key: "postmark"
                 },
                 admin
               )

      assert guidance =~ "never set over MCP"
      assert guidance =~ "Settings"

      binding = binding_for(project.slug, "POSTMARK_API_KEY")
      assert binding.is_active == false
      assert binding.via == :bundle
    end
  end

  describe "set_binding / remove_binding (Tier 2 mapping, no value)" do
    test "creates an active bundle binding and removes it (admin)", %{
      admin: admin,
      project: project
    } do
      assert {:ok, _} =
               run(
                 :set_binding,
                 %{
                   project: project.slug,
                   env_key: "POSTMARK_API_KEY",
                   secret_service: "email",
                   secret_key: "postmark"
                 },
                 admin
               )

      b = binding_for(project.slug, "POSTMARK_API_KEY")
      assert b.is_active == true
      assert b.via == :bundle

      assert {:ok, _} =
               run(:remove_binding, %{project: project.slug, env_key: "POSTMARK_API_KEY"}, admin)

      refute binding_for(project.slug, "POSTMARK_API_KEY")
    end

    # B-20: set_secret stages INACTIVE and its guidance says to activate with
    # set_binding; that used to crash on the unique (project, env var) index.
    test "activates a binding staged by set_secret: same row, active (admin)", %{
      admin: admin,
      project: project
    } do
      args = %{
        project: project.slug,
        env_key: "POSTMARK_API_KEY",
        secret_service: "email",
        secret_key: "postmark",
        via: "env_file"
      }

      assert {:ok, guidance} = run(:stage_secret, args, admin)
      assert guidance =~ "set_binding"
      staged = binding_for(project.slug, "POSTMARK_API_KEY")
      assert staged.is_active == false

      assert {:ok, msg} = run(:set_binding, args, admin)
      assert msg =~ "activated"
      assert msg =~ "secret value is not set yet"

      b = binding_for(project.slug, "POSTMARK_API_KEY")
      assert b.id == staged.id
      assert b.is_active == true
      assert b.via == :env_file
      assert length(bindings_for(project.slug, "POSTMARK_API_KEY")) == 1
    end

    test "re-pointing an existing binding updates it in place (admin)", %{
      admin: admin,
      project: project
    } do
      base = %{project: project.slug, env_key: "POSTMARK_API_KEY", secret_key: "postmark"}
      assert {:ok, _} = run(:set_binding, Map.put(base, :secret_service, "email"), admin)

      assert {:ok, msg} =
               run(
                 :set_binding,
                 base |> Map.put(:secret_service, "mail") |> Map.put(:via, "env_file"),
                 admin
               )

      assert msg =~ "updated"
      b = binding_for(project.slug, "POSTMARK_API_KEY")
      assert b.secret_service == "mail"
      assert b.via == :env_file
      assert length(bindings_for(project.slug, "POSTMARK_API_KEY")) == 1
    end

    # Review of B-20: re-pointing without `via` must not silently move an
    # on-disk binding into the bundle.
    test "updating without via keeps the binding's delivery (admin)", %{
      admin: admin,
      project: project
    } do
      base = %{project: project.slug, env_key: "POSTMARK_API_KEY", secret_key: "postmark"}

      assert {:ok, _} =
               run(
                 :set_binding,
                 base |> Map.put(:secret_service, "email") |> Map.put(:via, "env_file"),
                 admin
               )

      assert {:ok, msg} = run(:set_binding, Map.put(base, :secret_service, "mail"), admin)
      assert msg =~ "via env_file"

      b = binding_for(project.slug, "POSTMARK_API_KEY")
      assert b.secret_service == "mail"
      assert b.via == :env_file
    end

    test "an explicit via on update still changes the delivery (admin)", %{
      admin: admin,
      project: project
    } do
      base = %{
        project: project.slug,
        env_key: "POSTMARK_API_KEY",
        secret_service: "email",
        secret_key: "postmark"
      }

      assert {:ok, _} = run(:set_binding, Map.put(base, :via, "env_file"), admin)
      assert {:ok, _} = run(:set_binding, Map.put(base, :via, "bundle"), admin)
      assert binding_for(project.slug, "POSTMARK_API_KEY").via == :bundle
    end
  end

  describe "setup_github (B-24)" do
    test "is forbidden for a non-admin actor", %{user: user, project: project} do
      assert {:error, %Forbidden{}} = run(:setup_github, %{project: project.slug}, user)
    end

    test "says plainly when GitHub is not connected (admin)", %{admin: admin, project: project} do
      assert {:error, error} = run(:setup_github, %{project: project.slug}, admin)
      assert Exception.message(error) =~ "GitHub is not connected"
    end

    test "summarises what it did (admin)", %{admin: admin, project: project} do
      previous = Application.fetch_env(:ops_center, :github_http_opts)

      Application.put_env(:ops_center, :github_http_opts,
        plug: {Req.Test, __MODULE__.GitHub},
        retry: false
      )

      on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:ops_center, :github_http_opts, v)
          :error -> Application.delete_env(:ops_center, :github_http_opts)
        end
      end)

      Req.Test.stub(__MODULE__.GitHub, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/repos/test/" <> _} ->
            if String.ends_with?(conn.request_path, "/keys"),
              do: Req.Test.json(conn, [%{"id" => 1, "title" => "manual", "read_only" => true}]),
              else: Req.Test.json(conn, [])

          {"POST", _} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"id" => 42})
        end
      end)

      :ok =
        OpsCenter.Domain.Secret.set_secret("github", "access_token", "gho_test", "test", authorize?: false)

      assert {:ok, msg} = run(:setup_github, %{project: project.slug}, admin)
      assert msg =~ "deploy key: created (42)"
      assert msg =~ "webhook: created (42)"
      assert msg =~ "other deploy keys on the repo (not touched): manual (1)"
    end
  end

  describe "get_env (secrets fingerprinted, never decrypted)" do
    test "renders Tier-3 config + Tier-2 bindings; an unset secret shows VALUE NOT SET", %{
      admin: admin,
      project: project
    } do
      {:ok, _} =
        run(
          :set_config_key,
          %{project: project.slug, key: "APP_CAPS", value: "parse"},
          admin
        )

      {:ok, _} =
        run(
          :set_binding,
          %{
            project: project.slug,
            env_key: "POSTMARK_API_KEY",
            secret_service: "email",
            secret_key: "postmark"
          },
          admin
        )

      assert {:ok, env} = run(:get_env, %{project: project.slug}, admin)
      assert env =~ "APP_CAPS=parse"
      assert env =~ "POSTMARK_API_KEY → email/postmark"
      assert env =~ "VALUE NOT SET"
    end

    test "redacts a secret misfiled into Tier-3 config before the guard existed (B-2018)", %{
      admin: admin,
      project: project
    } do
      # Arrange: bypass set_config_key, as legacy rows did
      project
      |> Ash.Changeset.for_update(:update, %{
        config: %{"webhook_secret" => "0fefa3226953208a96afLEAK"}
      })
      |> Ash.update!(authorize?: false)

      # Act
      assert {:ok, env} = run(:get_env, %{project: project.slug}, admin)

      # Assert
      assert env =~ "webhook_secret=<redacted"
      refute env =~ "0fefa3226953208a96afLEAK"
    end
  end

  describe "regen_env" do
    test "recomputes the config hash for a project (admin)", %{admin: admin, project: project} do
      assert {:ok, msg} = run(:regen_env, %{project: project.slug}, admin)
      assert msg =~ "config hash"
    end
  end
end

defmodule OpsCenter.ReviewProbesTest do
  @moduledoc """
  B-1474 — the 2026-09 review remediation epic's scoreboard.

  These probes assert the DESIRED behaviour for the findings the 2026-09 code
  review reproduced against this codebase. Each one fails today for the reason
  its owning ticket documents, and flips green when that ticket ships. They are
  excluded from the default suite so the epic does not hold the repo red:

      mix test --only review_probe            # whole scoreboard
      mix test --only review_probe:SEC-02     # one finding

  The scoreboard is 7 probes here + 1 in the ops_center_runtime checkout (SDK-02 —
  the drain code is shared by every guest project, so its regression test lives
  next to the fix, and "green" there must not precede the dependency pin
  moving). 8 → 0 across the epic is the remaining-work number.

  A probe that fails for a reason OTHER than the documented one is a broken
  probe: fix the probe, never the expectation. Making a test match the code is
  the first anti-pattern this epic exists because of.

  | Finding | Owning ticket | Documented failure today                                    |
  |---------|---------------|-------------------------------------------------------------|
  | SEC-02  | B-1453        | disabled+consumed token re-serves the bundle to any caller   |
  | SEC-03  | B-1455        | `:bundle` DB_PASSWORD lands inside the on-disk DATABASE_URL  |
  | SEC-04  | B-1456        | `$(...)` in an env value executes when the guest sources it  |
  | SEC-07  | B-1458        | a rejected account's API key still returns 200 on /api/v1/me |
  | SEC-08  | B-1457        | release_cookie is a public? Project attribute                |
  | API-01  | B-1458        | the drain route has never worked (map into positional arg)   |
  | OTP-02  | B-1466        | SafeRead restores OpsCenter.Repo, not the caller's repo      |
  | SDK-02  | B-1467        | (ops_center_runtime suite) a raising idle? reports drain_safe     |
  """

  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.VmBootToken
  alias OpsCenter.Factory

  defp token_hash(token) do
    :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
  end

  defp api_key_for(user) do
    key = ApiKey.create!(user.id, %{label: "review-probe"}, authorize?: false)
    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  describe "SEC-02 (B-1453): disabling a consumed boot token must stop re-serving its bundle" do
    @tag review_probe: "SEC-02"
    test "consume from a different caller IP after disable returns {:error, :disabled}" do
      project = Factory.create!(:project)

      assert {:ok, %{token: token}} =
               Secrets.issue_boot_token(project, "server1", "abc123", "#{project.slug}-abc123", ttl_seconds: 60)

      # The VM legitimately consumed its bundle once.
      assert {:ok, _bundle} = Secrets.consume_token(token, "10.0.0.1")

      # TokenLifecycle retires it.
      {:ok, row} = VmBootToken.get_by_token_hash(token_hash(token), authorize?: false)

      row
      |> Ash.Changeset.for_update(:disable, %{}, authorize?: false)
      |> Ash.update!()

      # DESIRED: a *different* caller holding the same token file is refused.
      # TODAY: the disabled+consumed clause re-serves the sealed bundle to
      # anyone (see Secrets.consume_token/2's idempotent-despite-disabled branch).
      assert {:error, :disabled} = Secrets.consume_token(token, "203.0.113.55")
    end
  end

  describe "SEC-03 (B-1455): a :bundle secret must never reach the on-disk env file" do
    @tag review_probe: "SEC-03"
    test "a :bundle DB_PASSWORD is absent from the built env, including DATABASE_URL" do
      slug = "review-probe-#{System.unique_integer([:positive])}"
      password = "probe-db-pass-0192837465"

      project = Factory.create!(:project, %{slug: slug, database_name: "probe_db", port: 4000})

      :ok = Secret.set_secret(slug, "db_password", password, "review probe", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: slug,
            env_var_name: "DB_PASSWORD",
            secret_service: slug,
            secret_key: "db_password",
            via: :bundle
          },
          authorize?: false
        )

      # DESIRED: the bundle-only password appears nowhere in the serialised
      # host output — not raw, not as a derived field.
      # TODAY: build_map resolves DB_PASSWORD from EITHER binding class and
      # renders it inside DATABASE_URL (EnvBuilder.build_map/3's `||` fallback).
      env = EnvBuilder.build_map(project, "server1")

      refute (env["DATABASE_URL"] || "") =~ password,
             "DATABASE_URL carries a bundle-only password: #{inspect(env["DATABASE_URL"])}"

      refute Enum.any?(env, fn {_k, v} -> is_binary(v) and v =~ password end)
    end
  end

  describe "SEC-04 (B-1456): env values must survive a guest shell literally" do
    @tag review_probe: "SEC-04"
    test "command substitution in a config value does not execute when sourced" do
      project =
        Factory.create!(:project, %{
          slug: "review-probe-#{System.unique_integer([:positive])}",
          port: 4000,
          config: %{"REVIEW_PROBE" => "$(printf review-command-ran)"}
        })

      path =
        Path.join(System.tmp_dir!(), "review-probe-#{System.unique_integer([:positive])}.env")

      line =
        project
        |> EnvBuilder.build("server1")
        |> String.split("\n")
        |> Enum.find(&String.starts_with?(&1, "REVIEW_PROBE="))

      File.write!(path, line <> "\n")
      on_exit(fn -> File.rm(path) end)

      # DESIRED: sourcing the env file in a real shell yields the literal string.
      # TODAY: shell_quote/1 double-quotes but escapes only double quotes, so
      # $(...) and backticks execute when the guest init sources the file.
      {out, 0} = System.cmd("sh", ["-c", "set -a; . '#{path}'; printf '%s' \"$REVIEW_PROBE\""])

      assert out == "$(printf review-command-ran)",
             "the env file executed the embedded command; sh printed: #{inspect(out)}"
    end
  end

  describe "SEC-07 (B-1458): credentials must not outlive account rejection" do
    @tag review_probe: "SEC-07"
    test "the API key of a rejected account no longer authenticates", %{conn: conn} do
      admin = Factory.create!(:admin)
      plaintext = api_key_for(admin)

      admin
      |> Ash.Changeset.for_update(:reject_user, %{}, authorize?: false)
      |> Ash.update!()

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext}")
        |> get(~p"/api/v1/me")

      # DESIRED: 401/403 — RequireApiAuth must enforce an active account.
      # TODAY: the plug only checks that an actor exists, so the key returns 200.
      assert conn.status in [401, 403], "rejected account's API key got #{conn.status}"
    end
  end

  describe "SEC-08 (B-1457): the release cookie must not be a public attribute" do
    @tag review_probe: "SEC-08"
    test "Project does not expose release_cookie publicly" do
      names =
        Project
        |> Ash.Resource.Info.public_attributes()
        |> Enum.map(& &1.name)

      # DESIRED: the distribution cookie is secret-shaped and never public.
      # TODAY: project.ex declares `attribute :release_cookie, public? true`.
      refute :release_cookie in names
    end
  end

  describe "API-01 (B-1458): the server drain route must actually work" do
    @tag review_probe: "API-01"
    test "an admin API key can drain a valid server", %{conn: conn} do
      admin = Factory.create!(:admin)
      plaintext = api_key_for(admin)
      server = Factory.create!(:server)

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext}")
        |> post(~p"/api/servers/#{server.id}/drain")

      # DESIRED: the drain is accepted and the server enters :draining.
      # TODAY: ServerController passes %{server_id: id} into a positional
      # `args: [:server_id]` interface; Ash rejects the map and the route
      # returns 422 — drain via API has never worked.
      assert conn.status == 200, "drain route returned #{conn.status}"

      assert %{"status" => "draining"} = json_response(conn, 200)
    end
  end

  describe "OTP-02 (B-1466): SafeRead must preserve the caller's dynamic repo" do
    @tag review_probe: "OTP-02"
    test "a caller's pre-set dynamic repo survives a SafeRead with an explicit repo" do
      # Trap: the control-plane pool is disabled in the test config, which
      # short-circuits the dynamic-repo swap entirely and masks the bug.
      prev_pool = Application.get_env(:ops_center, :control_plane_pool)
      Application.put_env(:ops_center, :control_plane_pool, true)

      on_exit(fn ->
        Application.put_env(:ops_center, :control_plane_pool, prev_pool)
      end)

      # Simulate a caller that had already pointed OpsCenter.Repo somewhere else.
      _previous = OpsCenter.Repo.put_dynamic_repo(self())

      # The read itself is expected to fail against the unstarted control-plane
      # repo (SafeRead wraps that); what is under test is the restore.
      _result =
        SafeRead.read(Project,
          authorize?: false,
          repo: OpsCenter.ControlPlaneRepo
        )

      # DESIRED: the caller's prior dynamic repo is restored.
      # TODAY: every SafeRead wrapper's `after` unconditionally restores
      # OpsCenter.Repo, clobbering the caller's choice.
      assert OpsCenter.Repo.get_dynamic_repo() == self()
    end
  end
end

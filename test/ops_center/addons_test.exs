defmodule OpsCenter.AddonsTest do
  @moduledoc """
  B-5059: the add-on registry. Entries in the `addons` table (or the
  CODING_AGENT_URL environment as an implicit `agents` entry), manifests
  fetched and cached, sidebar nav filtered by role. Add-ons are stubbed with
  Req.Test through `:addon_http_opts`.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Addons
  alias OpsCenter.Factory
  alias OpsCenter.Integrations.CodingAgent

  @svc __MODULE__.Addon

  setup do
    saved =
      for key <- [
            :coding_agent_url,
            :coding_agent_token,
            :addon_http_opts,
            :coding_agent_http_opts
          ],
          do: {key, Application.fetch_env(:ops_center, key)}

    Application.delete_env(:ops_center, :coding_agent_url)
    Application.delete_env(:ops_center, :coding_agent_token)
    Application.put_env(:ops_center, :addon_http_opts, plug: {Req.Test, @svc})

    on_exit(fn ->
      Addons.reset_cache()

      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:ops_center, key, v)
          :error -> Application.delete_env(:ops_center, key)
        end
      end
    end)

    %{admin: Factory.create!(:admin)}
  end

  defp manifest(overrides \\ %{}) do
    Map.merge(
      %{
        "slug" => "agents",
        "name" => "Agents",
        "version" => "1.2.0",
        "contract_version" => 1,
        "mount_path" => "/agents",
        "capabilities" => ["ui", "approvals", "pulse"],
        "nav" => [
          %{"label" => "Overview", "path" => "/", "min_role" => "admin"},
          %{"label" => "Runs", "path" => "/runs", "min_role" => "user"}
        ]
      },
      overrides
    )
  end

  # Serves `manifest` for every add-on; records the bearer it was asked with.
  defp serve(fun) do
    test = self()

    Req.Test.stub(@svc, fn conn ->
      [auth | _] = Plug.Conn.get_req_header(conn, "authorization") ++ [nil]
      send(test, {:manifest_request, conn.host, conn.request_path, auth})

      case fun.(conn.host) do
        {:status, n} -> Plug.Conn.send_resp(conn, n, "nope")
        body -> Req.Test.json(conn, body)
      end
    end)
  end

  defp add!(admin, attrs) do
    {:ok, addon} =
      Addons.create(
        Map.merge(
          %{
            slug: "agents",
            name: "Agents",
            base_url: "http://agents.test",
            token: "agents-core-token",
            enabled: true
          },
          attrs
        ),
        admin
      )

    addon
  end

  describe "parse_manifest/2" do
    test "accepts a contract-1 manifest" do
      assert {:ok, m} = Addons.parse_manifest(manifest(), "agents")
      assert m.name == "Agents"
      assert m.mount_path == "/agents"
      assert m.capabilities == [:ui, :approvals, :pulse]
      assert [%{label: "Overview", path: "/", min_role: :admin}, _] = m.nav
    end

    test "rejects an unsupported contract version" do
      assert {:error, msg} = Addons.parse_manifest(manifest(%{"contract_version" => 2}), "agents")
      assert msg =~ "contract version 2"
    end

    test "rejects a manifest that names another slug" do
      assert {:error, msg} = Addons.parse_manifest(manifest(%{"slug" => "other"}), "agents")
      assert msg =~ "slug"
    end

    test "rejects a bad mount path or nav entry" do
      assert {:error, _} = Addons.parse_manifest(manifest(%{"mount_path" => "agents"}), "agents")

      assert {:error, _} =
               Addons.parse_manifest(
                 manifest(%{"nav" => [%{"label" => "X", "path" => "/x", "min_role" => "root"}]}),
                 "agents"
               )

      assert {:error, _} =
               Addons.parse_manifest(manifest(%{"nav" => [%{"path" => "/x"}]}), "agents")
    end
  end

  describe "list/0" do
    test "the coding-agent environment is an implicit agents entry" do
      assert Addons.list() == []

      Application.put_env(:ops_center, :coding_agent_url, "http://env-agents.test")
      Application.put_env(:ops_center, :coding_agent_token, "env-token")

      assert [%{slug: "agents", base_url: "http://env-agents.test", source: :env}] = Addons.list()
    end

    test "a registry entry named agents replaces the environment", %{admin: admin} do
      Application.put_env(:ops_center, :coding_agent_url, "http://env-agents.test")
      add!(admin, %{})

      assert [%{slug: "agents", base_url: "http://agents.test", source: :registry}] =
               Addons.list()
    end

    test "disabled entries are left out", %{admin: admin} do
      add!(admin, %{enabled: false})
      assert Addons.list() == []
    end
  end

  describe "refresh/0 and nav_for/1" do
    test "a healthy add-on shows its nav with prefixed links, fetched with its token", %{
      admin: admin
    } do
      add!(admin, %{})
      serve(fn _ -> manifest() end)

      :ok = Addons.refresh()

      assert_received {:manifest_request, "agents.test", "/api/addon/manifest", "Bearer agents-core-token"}

      assert [%{slug: "agents", name: "Agents", items: items}] = Addons.nav_for(admin)

      assert [%{label: "Overview", href: "/agents"}, %{label: "Runs", href: "/agents/runs"}] =
               items

      assert %{"agents" => %{status: :healthy, version: "1.2.0"}} = Addons.status()
    end

    test "nav entries are filtered by role", %{admin: admin} do
      add!(admin, %{})
      serve(fn _ -> manifest() end)
      :ok = Addons.refresh()

      assert [%{items: [%{label: "Runs"}]}] = Addons.nav_for(Factory.create!(:user))
      assert [] = Addons.nav_for(%{platform_role: :mission_user})
    end

    test "an unreachable add-on or a rejected manifest is hidden", %{admin: admin} do
      add!(admin, %{})
      serve(fn _ -> {:status, 503} end)
      :ok = Addons.refresh()

      assert Addons.nav_for(admin) == []
      assert %{"agents" => %{status: :unhealthy, error: error}} = Addons.status()
      assert error =~ "503"

      serve(fn _ -> manifest(%{"contract_version" => 9}) end)
      :ok = Addons.refresh()
      assert Addons.nav_for(admin) == []
      assert %{"agents" => %{status: :unhealthy}} = Addons.status()
    end

    test "an add-on without the ui capability has no sidebar section", %{admin: admin} do
      add!(admin, %{})
      serve(fn _ -> manifest(%{"capabilities" => ["approvals"]}) end)
      :ok = Addons.refresh()
      assert Addons.nav_for(admin) == []
    end
  end

  describe "CodingAgent" do
    test "reads its URL and token from the registry entry", %{admin: admin} do
      add!(admin, %{})
      test = self()
      Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @svc})

      Req.Test.stub(@svc, fn conn ->
        send(test, {:called, conn.host, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, %{cards: []})
      end)

      assert CodingAgent.configured?()
      assert {:ok, []} = CodingAgent.gate_cards(nil)
      assert_received {:called, "agents.test", ["Bearer agents-core-token"]}
    end
  end

  test "the token is stored encrypted in the secret store, not on the entry", %{admin: admin} do
    addon = add!(admin, %{})
    refute Map.has_key?(Map.from_struct(addon), :token)
    assert addon.credential_key == "AGENTS_TOKEN"

    {:ok, secret} =
      OpsCenter.Domain.Secret.get_by_service_and_key("addons", "AGENTS_TOKEN", authorize?: false)

    refute secret.encrypted_value =~ "agents-core-token"
    assert {:ok, "agents-core-token"} = OpsCenter.Vault.decrypt(secret.encrypted_value)
  end

  test "members cannot change the registry" do
    assert {:error, _} =
             Addons.create(
               %{slug: "x", name: "X", base_url: "http://x.test", token: "t", enabled: true},
               Factory.create!(:user)
             )
  end
end

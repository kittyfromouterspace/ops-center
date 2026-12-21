defmodule OpsCenter.Startup.OauthClientsTest do
  @moduledoc """
  Boot-time registration of the static OAuth 2.1 clients (B-1266 without
  mix — deployed nodes have no mix available, so the runtime-config list is
  the registration mechanism for prod).

  The guarantee: boot config lands in `oauth_clients` through the same
  actions `mix ops_center.oauth.register_client` uses, re-runs are
  idempotent (a re-typed redirect URI fixes itself), and one malformed
  entry can neither take the node down nor block the good entries.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Accounts.OauthClient
  alias OpsCenter.Startup.OauthClients

  require Ash.Query

  setup do
    on_exit(fn -> Application.delete_env(:ops_center, :oauth_static_clients) end)

    :ok
  end

  defp with_clients(clients, fun) do
    Application.put_env(:ops_center, :oauth_static_clients, clients)
    result = fun.()
    Application.delete_env(:ops_center, :oauth_static_clients)
    result
  end

  defp find(name) do
    OauthClient
    |> Ash.Query.filter(client_name: name)
    |> Ash.read_one!(authorize?: false)
  end

  test "no config is a plain no-op" do
    Application.delete_env(:ops_center, :oauth_static_clients)
    assert OauthClients.reconcile() == :ok
  end

  test "an empty list is a plain no-op" do
    with_clients([], fn ->
      assert OauthClients.reconcile() == :ok
    end)
  end

  test "a configured client is registered exactly as the mix task would" do
    with_clients(
      [
        %{
          client_name: "ops_center_mobile",
          redirect_uris: ["opscentermobile://oauth/callback"],
          scope: "api"
        }
      ],
      fn ->
        assert OauthClients.reconcile() == :ok

        client = find("ops_center_mobile")
        assert client.redirect_uris == ["opscentermobile://oauth/callback"]
        assert client.grant_types == ["authorization_code", "refresh_token"]
        assert client.response_types == ["code"]
        assert client.token_endpoint_auth_method == "none"
        assert client.scope == "api"
        # The client_id is the row's UUID — non-secret by design, but it
        # must EXIST so it can be printed and wired into the client.
        assert client.id
      end
    )
  end

  test "the default scope is api, honouring an explicit override" do
    with_clients(
      [
        %{client_name: "a_default_scope", redirect_uris: ["https://a.example/callback"]},
        %{
          client_name: "b_explicit_scope",
          redirect_uris: ["https://b.example/callback"],
          scope: "api admin"
        }
      ],
      fn ->
        assert OauthClients.reconcile() == :ok
        assert find("a_default_scope").scope == "api"
        assert find("b_explicit_scope").scope == "api admin"
      end
    )
  end

  test "re-reconciling updates the redirects in place instead of duplicating the row" do
    with_clients(
      [%{client_name: "mobile", redirect_uris: ["https://old.example/callback"]}],
      fn ->
        assert OauthClients.reconcile() == :ok
        first = find("mobile")
        assert first.redirect_uris == ["https://old.example/callback"]

        # Same client, re-typed URI: the boot reconcile is how it self-heals.
        Application.put_env(:ops_center, :oauth_static_clients, [
          %{client_name: "mobile", redirect_uris: ["opscentermobile://oauth/callback"]}
        ])

        assert OauthClients.reconcile() == :ok
        second = find("mobile")

        assert second.redirect_uris == ["opscentermobile://oauth/callback"]
        assert second.id == first.id
      end
    )

    # One-and-only-one row for the name.
    rows =
      OauthClient
      |> Ash.Query.filter(client_name: "mobile")
      |> Ash.read!(authorize?: false)

    assert length(rows) == 1
  end

  test "a malformed entry is skipped, and the good entries still land" do
    with_clients(
      [
        "not-a-map",
        %{redirect_uris: ["https://no-name.example/callback"]},
        %{client_name: "no_redirects", redirect_uris: []},
        %{client_name: "good", redirect_uris: ["https://good.example/callback"]}
      ],
      fn ->
        assert OauthClients.reconcile() == :ok
        assert find("good")
        assert is_nil(find("no_redirects"))
      end
    )
  end

  test "the supervised child is present by default and gated off in test config" do
    prev = Application.get_env(:ops_center, :start_oauth_clients)

    on_exit(fn ->
      if is_nil(prev) do
        Application.delete_env(:ops_center, :start_oauth_clients)
      else
        Application.put_env(:ops_center, :start_oauth_clients, prev)
      end
    end)

    Application.delete_env(:ops_center, :start_oauth_clients)
    assert OpsCenter.Application.oauth_clients_child() == [OauthClients]

    Application.put_env(:ops_center, :start_oauth_clients, false)
    assert OpsCenter.Application.oauth_clients_child() == []
  end

  test "skip_consent follows the config: set when true, cleared when absent (B-5092)" do
    entry = %{client_name: "agents", redirect_uris: ["https://ops.example.org/agents/cb"]}

    with_clients([Map.put(entry, :skip_consent, true)], fn -> OauthClients.reconcile() end)
    assert find("agents").skip_consent == true

    with_clients([entry], fn -> OauthClients.reconcile() end)
    assert find("agents").skip_consent == false

    with_clients([Map.put(entry, :skip_consent, "yes")], fn -> OauthClients.reconcile() end)
    assert find("agents").skip_consent == false
  end

  test "a new client without the key does not skip consent (B-5092)" do
    with_clients([%{client_name: "plain", redirect_uris: ["https://x.example/cb"]}], fn ->
      OauthClients.reconcile()
    end)

    assert find("plain").skip_consent == false
  end
end

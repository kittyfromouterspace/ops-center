defmodule OpsCenter.Infrastructure.ProjectQueryCredentialTest do
  @moduledoc """
  B-4852: the tenant query broker dials `<slug>_ro` with that role's own
  generated credential (an encrypted Secret), never the app's DB_PASSWORD,
  and its TLS mode is configurable.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.ProjectQuery

  setup do
    keys = [:project_query_shared_password, :project_query_ssl, :project_query_ssl_cacertfile]
    prev = Map.new(keys, &{&1, Application.get_env(:ops_center, &1)})

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:ops_center, k)
        {k, v} -> Application.put_env(:ops_center, k, v)
      end)
    end)

    Enum.each(keys, &Application.delete_env(:ops_center, &1))
    %{slug: "pq-#{System.unique_integer([:positive])}"}
  end

  test "without a stored _ro credential the broker refuses (no app password fallback)", %{
    slug: slug
  } do
    assert {:error, :no_ro_credential} = ProjectQuery.ro_credential(slug)
  end

  test "generate_ro_credential stores a fresh random secret the broker then uses", %{slug: slug} do
    assert {:ok, statement} = ProjectQuery.generate_ro_credential(slug)
    assert {:ok, pw} = ProjectQuery.ro_credential(slug)
    assert byte_size(pw) >= 32
    assert statement =~ ~s(ALTER ROLE "#{slug}_ro" PASSWORD)

    {:ok, secret} =
      Secret.get_by_service_and_key("project_query", "#{slug}_ro", authorize?: false)

    refute secret.encrypted_value =~ pw

    assert {:ok, _} = ProjectQuery.generate_ro_credential(slug)
    assert {:ok, pw2} = ProjectQuery.ro_credential(slug)
    refute pw2 == pw
  end

  test "TLS is off by default, and require/verify are configurable" do
    assert ProjectQuery.ssl_opts() == false

    Application.put_env(:ops_center, :project_query_ssl, :require)
    assert [verify: :verify_none] = ProjectQuery.ssl_opts()

    Application.put_env(:ops_center, :project_query_ssl, :verify)
    Application.put_env(:ops_center, :project_query_ssl_cacertfile, "/etc/ssl/pg-ca.pem")
    opts = ProjectQuery.ssl_opts()
    assert opts[:verify] == :verify_peer
    assert opts[:cacertfile] == "/etc/ssl/pg-ca.pem"
  end
end

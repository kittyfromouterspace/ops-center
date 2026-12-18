defmodule OpsCenter.ControlPlane.SecretsTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.VmBootToken

  defp hash(token), do: :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)

  defp bundle_project do
    OpsCenter.Factory.create!(:project, %{
      slug: "ba-#{System.unique_integer([:positive])}",
      database_name: "none",
      port: 4001
    })
  end

  defp add_bundle_binding(slug, env_var, secret_key, value) do
    :ok = Secret.set_secret(slug, secret_key, value, "deploy key", authorize?: false)

    {:ok, _} =
      ContainerBinding.create_binding(
        %{
          project_slug: slug,
          env_var_name: env_var,
          secret_service: slug,
          secret_key: secret_key,
          via: :bundle
        },
        authorize?: false
      )

    :ok
  end

  describe "consume_token/2" do
    test "rejects expired unconsumed tokens" do
      project = OpsCenter.Factory.create!(:project)

      assert {:ok, %{token: token}} =
               Secrets.issue_boot_token(project, "server1", "abc123", "project-abc123", ttl_seconds: -1)

      assert {:error, :expired} = Secrets.consume_token(token, "172.20.1.10")
    end

    test "allows idempotent fetch after a consumed token expires" do
      project = OpsCenter.Factory.create!(:project)

      assert {:ok, %{token: token}} =
               Secrets.issue_boot_token(project, "server1", "abc123", "project-abc123", ttl_seconds: 60)

      assert {:ok, bundle} = Secrets.consume_token(token, "172.20.1.10")

      {:ok, row} = VmBootToken.get_by_token_hash(hash(token), authorize?: false)

      Repo.query!(
        "UPDATE vm_boot_tokens SET expires_at = $1 WHERE id = $2",
        [DateTime.shift(DateTime.utc_now(), second: -1), Ecto.UUID.dump!(row.id)]
      )

      assert {:ok, ^bundle} = Secrets.consume_token(token, "172.20.1.10")
    end
  end

  describe "refresh_boot_token/2 (B-069)" do
    test "rotates the token: the new token consumes, the old one is rejected" do
      project = OpsCenter.Factory.create!(:project)

      {:ok, %{token: old_token, token_row: row}} =
        Secrets.issue_boot_token(project, "server1", "abc123", "project-abc123", ttl_seconds: 60)

      assert {:ok, %{token: new_token, token_row: refreshed}} = Secrets.refresh_boot_token(row)

      assert new_token != old_token
      # Still an unconsumed first-boot credential.
      assert is_nil(refreshed.consumed_at)

      # Old token no longer resolves (its hash was rotated off the row).
      assert {:error, :not_found} = Secrets.consume_token(old_token, "172.20.1.10")
      # New token fetches the (unchanged) bundle.
      assert {:ok, _bundle} = Secrets.consume_token(new_token, "172.20.1.10")
    end

    test "rescues an already-expired unconsumed token (fresh TTL)" do
      project = OpsCenter.Factory.create!(:project)

      {:ok, %{token: token, token_row: row}} =
        Secrets.issue_boot_token(project, "server1", "abc123", "project-abc123", ttl_seconds: -1)

      # The original token is dead on arrival.
      assert {:error, :expired} = Secrets.consume_token(token, "172.20.1.10")

      assert {:ok, %{token: new_token}} = Secrets.refresh_boot_token(row, ttl_seconds: 300)
      assert {:ok, _bundle} = Secrets.consume_token(new_token, "172.20.1.10")
    end

    test "B-091: re-seals on rotation so a binding added after issue reaches the new token" do
      project = bundle_project()

      {:ok, %{token_row: row}} =
        Secrets.issue_boot_token(project, "server1", "abc123", "#{project.slug}-abc123", ttl_seconds: 60)

      # Operator adds a :bundle deploy-key binding AFTER the token was minted.
      :ok = add_bundle_binding(project.slug, "DEPLOY_KEY_FOO", "deploy_key_foo", "KEY-MATERIAL")

      {:ok, %{token: new_token}} = Secrets.refresh_boot_token(row)

      assert {:ok, bundle} = Secrets.consume_token(new_token, "172.20.1.10")
      assert bundle["DEPLOY_KEY_FOO"] == "KEY-MATERIAL"
    end
  end

  describe "reseal_for_replica/4 (B-091)" do
    test "re-seals a running VM's consumed token to include a binding added after boot" do
      project = bundle_project()

      {:ok, %{token: token}} =
        Secrets.issue_boot_token(project, "server1", "abc123", "#{project.slug}-abc123", ttl_seconds: 60)

      # VM boots and consumes its token — frozen snapshot, no deploy key yet.
      assert {:ok, bundle0} = Secrets.consume_token(token, "10.0.0.1")
      refute Map.has_key?(bundle0, "DEPLOY_KEY_FOO")

      :ok = add_bundle_binding(project.slug, "DEPLOY_KEY_FOO", "deploy_key_foo", "KEY-MATERIAL")

      # Config convergence (apply_config) re-seals the delivery token in place.
      assert :ok = Secrets.reseal_for_replica(project.slug, "abc123", "server1", "cfg-new")

      # The VM re-fetches with the SAME token (idempotent restart) and now
      # gets the new key — reboot-durable, no full version swap required.
      assert {:ok, bundle1} = Secrets.consume_token(token, "10.0.0.1")
      assert bundle1["DEPLOY_KEY_FOO"] == "KEY-MATERIAL"
      assert bundle1["CONFIG_HASH"] == "cfg-new"
    end

    test "re-seal does not rotate token_hash (the VM keeps using its on-disk token)" do
      project = bundle_project()

      {:ok, %{token: token}} =
        Secrets.issue_boot_token(project, "server1", "abc123", "#{project.slug}-abc123", ttl_seconds: 60)

      {:ok, _} = Secrets.consume_token(token, "10.0.0.1")

      {:ok, before} =
        VmBootToken.get_by_token_hash(hash(token), authorize?: false)

      assert :ok = Secrets.reseal_for_replica(project.slug, "abc123", "server1", nil)

      {:ok, after_row} =
        VmBootToken.get_by_token_hash(hash(token), authorize?: false)

      assert after_row.id == before.id
      assert after_row.token_hash == before.token_hash
    end

    test "is a no-op when the replica has no consumed token" do
      slug = "nope-#{System.unique_integer([:positive])}"
      assert :ok = Secrets.reseal_for_replica(slug, "abc123", "server1", nil)
    end
  end

  describe "delivery_token_present?/4 (B-339)" do
    test "true only once THIS VM has consumed a token" do
      project = OpsCenter.Factory.create!(:project)
      vm = "#{project.slug}-abc123"

      refute Secrets.delivery_token_present?(project.slug, "abc123", "server1", vm)

      {:ok, %{token: token}} =
        Secrets.issue_boot_token(project, "server1", "abc123", vm, ttl_seconds: 60)

      # Issued but never fetched is not a re-boot credential.
      refute Secrets.delivery_token_present?(project.slug, "abc123", "server1", vm)

      {:ok, _} = Secrets.consume_token(token, "10.0.0.1")
      assert Secrets.delivery_token_present?(project.slug, "abc123", "server1", vm)
    end

    test "a co-located sibling placement's consumed token does not count for this VM" do
      # example_app web + ingest share (slug, artifact, server4). The replica-triple
      # lookup alone would report the web VM covered by ingest's row.
      project = OpsCenter.Factory.create!(:project)
      ingest_vm = "#{project.slug}-ingest-abc123"
      web_vm = "#{project.slug}-abc123"

      {:ok, %{token: token}} =
        Secrets.issue_boot_token(project, "server4", "abc123", ingest_vm, ttl_seconds: 60)

      {:ok, _} = Secrets.consume_token(token, "10.0.0.2")

      assert Secrets.delivery_token_present?(project.slug, "abc123", "server4", ingest_vm)
      refute Secrets.delivery_token_present?(project.slug, "abc123", "server4", web_vm)
    end
  end
end

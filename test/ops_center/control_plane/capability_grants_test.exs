defmodule OpsCenter.ControlPlane.CapabilityGrantsTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Domain.CapabilityGrant

  require Ash.Query

  describe "issue/2 (B-1452)" do
    test "returns the plaintext exactly once and stores only its hash" do
      {:ok, grant, plaintext} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "example_app@server6/placement:ingest",
          slug: "example_app",
          server_name: "server6",
          placement_name: "ingest",
          capabilities: [:heartbeat_write]
        )

      assert is_binary(plaintext)
      assert plaintext != ""

      assert grant.grant_type == :runtime_heartbeat
      assert grant.subject == "example_app@server6/placement:ingest"
      assert grant.capabilities == [:heartbeat_write]
      assert grant.token_hash == CapabilityGrants.hash_token(plaintext)
      assert is_nil(grant.revoked_at)
      assert grant.status == :active
      assert grant.issued_at

      # Plaintext is not persisted anywhere on the row.
      map = Map.from_struct(grant)
      refute Map.has_key?(map, :token)
      refute map |> Map.values() |> Enum.any?(&(&1 == plaintext))
    end

    test "requires the subject-bound scope fields per grant type" do
      assert {:error, %Ash.Error.Invalid{}} =
               CapabilityGrants.issue(:runtime_heartbeat,
                 subject: "example_app@server6/placement:ingest",
                 capabilities: [:heartbeat_write]
               )
    end
  end

  describe "verify/1" do
    test "accepts a live grant and returns it" do
      {:ok, _grant, plaintext} =
        CapabilityGrants.issue(:host_observation,
          subject: "fusebox/server4",
          server_name: "server4",
          capabilities: [:host_facts_write, :security_events_write]
        )

      assert {:ok, %CapabilityGrant{} = grant} = CapabilityGrants.verify(plaintext)
      assert grant.grant_type == :host_observation
      assert grant.server_name == "server4"
      assert :host_facts_write in grant.capabilities
    end

    test "rejects an unknown token" do
      assert {:error, :not_found} = CapabilityGrants.verify("no-such-token")
    end

    test "rejects a revoked grant" do
      {:ok, grant, plaintext} =
        CapabilityGrants.issue(:build_worker,
          subject: "build_agent",
          capabilities: [:build_claim, :artifact_write]
        )

      assert :ok = CapabilityGrants.revoke(grant)
      assert {:error, :revoked} = CapabilityGrants.verify(plaintext)
    end

    test "rejects an expired grant" do
      {:ok, _grant, plaintext} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "app_c@server5",
          slug: "third_app",
          server_name: "server5",
          expires_at: DateTime.shift(DateTime.utc_now(), second: -1),
          capabilities: [:heartbeat_write]
        )

      assert {:error, :expired} = CapabilityGrants.verify(plaintext)
    end

    test "two grants for DIFFERENT seats hold distinct tokens (slice 3: same-subject same-seat is refused by the seat index)" do
      {:ok, _g1, t1} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "example_app@server4",
          slug: "example_app",
          server_name: "server4",
          capabilities: [:heartbeat_write]
        )

      {:ok, _g2, t2} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "example_app@server4/placement:ingest",
          slug: "example_app",
          server_name: "server4",
          placement_name: "ingest",
          capabilities: [:heartbeat_write]
        )

      assert t1 != t2
      assert {:ok, _} = CapabilityGrants.verify(t1)
      assert {:ok, _} = CapabilityGrants.verify(t2)
    end
  end

  describe "touch_used/2" do
    test "stamps the audit fields without breaking the grant" do
      {:ok, grant, plaintext} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "example_app@server6/placement:ingest",
          slug: "example_app",
          server_name: "server6",
          placement_name: "ingest",
          capabilities: [:heartbeat_write]
        )

      assert :ok = CapabilityGrants.touch_used(grant, "172.20.6.20")
      assert {:ok, refreshed} = CapabilityGrants.verify(plaintext)
      assert refreshed.last_used_at
      assert refreshed.calling_ip == "172.20.6.20"
    end
  end

  describe "reads never return plaintext (B-1452 acceptance)" do
    test "the resource has no plaintext-bearing field at all" do
      attribute_names =
        CapabilityGrant |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

      refute :token in attribute_names
      assert :token_hash in attribute_names
    end
  end

  describe "issue_or_existing/2 (slice 3: stable re-render)" do
    test "returns the SAME plaintext for the same subject" do
      attrs = [
        subject: "example_app@server4",
        slug: "example_app",
        server_name: "server4",
        capabilities: [:heartbeat_write]
      ]

      {:ok, _g1, t1} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)
      {:ok, _g2, t2} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)

      assert t1 == t2

      active =
        CapabilityGrant
        |> Ash.Query.filter(slug == ^"example_app" and server_name == ^"server4" and status == :active)
        |> Ash.read!(authorize?: false)

      assert length(active) == 1
    end

    test "an EXPIRED grant in the seat is revoked and replaced (the unique index must not deadlock rotation)" do
      attrs = [
        subject: "app_c@server5",
        slug: "third_app",
        server_name: "server5",
        expires_at: DateTime.shift(DateTime.utc_now(), second: -1),
        capabilities: [:heartbeat_write]
      ]

      {:ok, _old, t1} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)
      assert {:error, :expired} = CapabilityGrants.verify(t1)

      {:ok, fresh, t2} = CapabilityGrants.issue_or_existing(:runtime_heartbeat, attrs)

      assert t2 != t1
      assert match?({:ok, %CapabilityGrant{}}, CapabilityGrants.verify(t2))
      assert fresh.rotation_generation == 1
    end

    test "a bare second issue/2 for the same active subject is refused by the unique index" do
      attrs = %{
        subject: "blog@server4",
        slug: "blog",
        server_name: "server4",
        capabilities: [:heartbeat_write]
      }

      {:ok, _g1, _t1} = CapabilityGrants.issue(:runtime_heartbeat, attrs)

      assert {:error, _} = CapabilityGrants.issue(:runtime_heartbeat, attrs)
    end
  end
end

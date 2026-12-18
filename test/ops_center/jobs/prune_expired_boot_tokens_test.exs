defmodule OpsCenter.Jobs.PruneExpiredBootTokensTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Jobs.PruneExpiredBootTokens
  alias OpsCenter.Repo

  # B-105 part 3 + B-155: bound vm_boot_tokens growth. Never-consumed expired
  # tokens are unconsumable (300s TTL) so they're pruned after a SHORT 1-day
  # grace.
  #
  # B-1549: a consumed token is the VM's re-boot credential — `consume_token`
  # re-serves it on every BEAM restart. It is kept while its VM is still a
  # replica, and only its forensic copy is pruned (>7d) once the VM is gone.
  # Consumed rows here carry a LAPSED TTL, as every real one does: the original
  # test gave them a fresh `expires_at`, the one shape production never has, and
  # so never saw the expiry clause delete them.

  setup do
    project = OpsCenter.Factory.create!(:project)
    %{project_id: Ecto.UUID.dump!(project.id)}
  end

  test "prunes never-consumed expired >1d and gone-VM consumed >7d; keeps live, just-expired and in-use",
       %{
         project_id: project_id
       } do
    server_id = insert_server("server-b1549")
    insert_replica(project_id, server_id, "vm-live-replica")

    # expired 30d ago, never consumed → DELETE (the bulk class)
    insert_token(project_id, "vm-old-expired", expires_age_days: 30)
    # expired 2d ago, never consumed → DELETE (B-155: >1d grace)
    insert_token(project_id, "vm-recent-expired", expires_age_days: 2)
    # expired ~now, never consumed (inside the 1d grace) → KEEP
    insert_token(project_id, "vm-just-expired", expires_age_days: 0)
    # live: expires in the future → KEEP
    insert_token(project_id, "vm-live", expires_age_days: -1)

    # consumed 30d ago by a VM that no longer exists → DELETE (stale forensics)
    insert_token(project_id, "vm-old-consumed", expires_age_days: 30, consumed_age_days: 30)
    # consumed 2d ago, TTL long lapsed → KEEP. B-1549 regression: the old
    # `expires_at < now - 1d` clause deleted exactly this row.
    insert_token(project_id, "vm-recent-consumed", expires_age_days: 2, consumed_age_days: 2)
    # consumed 30d ago, but the VM is still a replica on that server → KEEP: it is
    # the credential that VM presents on its next restart.
    insert_token(project_id, "vm-live-replica", expires_age_days: 30, consumed_age_days: 30)

    assert :ok = PruneExpiredBootTokens.perform(%Oban.Job{})

    assert remaining(project_id) == [
             "vm-just-expired",
             "vm-live",
             "vm-live-replica",
             "vm-recent-consumed"
           ]
  end

  test "a replica with the same vm_name on a DIFFERENT server does not protect the token", %{
    project_id: project_id
  } do
    other_server_id = insert_server("server-b1549-other")
    insert_replica(project_id, other_server_id, "vm-moved")

    insert_token(project_id, "vm-moved", expires_age_days: 30, consumed_age_days: 30)

    assert :ok = PruneExpiredBootTokens.perform(%Oban.Job{})

    assert remaining(project_id) == []
  end

  test "no-op when nothing is terminal/old" do
    assert :ok = PruneExpiredBootTokens.perform(%Oban.Job{})
  end

  defp insert_server(name) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO servers (id, name, hostname, ip_address, wireguard_ip, inserted_at, updated_at)
        VALUES (gen_random_uuid(), $1, $1, $1 || '.test', $1 || '.wg',
                (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
        RETURNING id
        """,
        [name]
      )

    id
  end

  defp insert_replica(project_id, server_id, vm_name) do
    Repo.query!(
      """
      INSERT INTO replica_states (id, project_id, server_id, vm_name, health, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, $2, $3, 'ok',
              (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
      """,
      [project_id, server_id, vm_name]
    )
  end

  defp insert_token(project_id, vm, opts) do
    expires_age = Keyword.get(opts, :expires_age_days, 0)

    consumed_sql =
      case Keyword.fetch(opts, :consumed_age_days) do
        {:ok, d} -> "(now() AT TIME ZONE 'utc') - make_interval(days => #{d})"
        :error -> "NULL"
      end

    Repo.query!(
      """
      INSERT INTO vm_boot_tokens
        (id, project_id, slug, artifact_hash, server_name, vm_name, token_hash,
         sealed_bundle, issued_at, expires_at, consumed_at, status, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, 'blog', 'abc', 'server-b1549', $2, 'h_' || $2,
              ''::bytea,
              (now() AT TIME ZONE 'utc'),
              (now() AT TIME ZONE 'utc') - make_interval(days => $3),
              #{consumed_sql},
              'active',
              (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
      """,
      [project_id, vm, expires_age]
    )
  end

  defp remaining(project_id) do
    %{rows: [[vms]]} =
      Repo.query!(
        "SELECT coalesce(array_agg(vm_name ORDER BY vm_name), '{}') FROM vm_boot_tokens WHERE project_id = $1",
        [project_id]
      )

    vms
  end
end

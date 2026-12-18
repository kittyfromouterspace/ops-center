defmodule OpsCenter.Domain.HostFact do
  @moduledoc """
  Latest host storage facts per server (B-434).

  Fusebox's `HostFactsPump` posts a slow-cadence (~60s) snapshot of the deeper
  storage picture the liveness heartbeat hides — every zpool, per-dataset
  `available`/`usedbysnapshots` (the B-204 reservation + snapshot-leak tells),
  per-mount `df`, and the meili snapshot usage. One **upserted row per server**
  (current state, not time-series) so the daily sweep agent can query meili
  fullness + pool capacity + snapshot bloat without SSH (the 2026-06-29 sweep
  found a meili dataset at 98% and 215 GB of stale snapshots by SSH alone).

  The structured sections ride `pools` / `datasets` / `mounts` / `meili`; a few
  derived scalars (`worst_pool_cap_pct`, `meili_mount_pct`,
  `meili_snapshot_count`, `meili_usedbysnapshots_bytes`) are extracted at ingest
  so a future alert rule (or an Ash filter) can flag the two failure classes —
  meili-full and snapshot-leak — without walking the arrays.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "host_facts"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :latest
    define :upsert_for_server
  end

  actions do
    defaults [:read, :destroy]

    read :latest do
      description "Latest host storage facts (one row per server), newest first."
      prepare build(sort: [collected_at: :desc])
    end

    create :upsert_for_server do
      accept [
        :server_name,
        :collected_at,
        :pools,
        :datasets,
        :mounts,
        :volumes,
        :meili,
        :meili_recv,
        :services,
        :failed_units,
        :running_units,
        :control_plane_edge,
        :edge_healthy,
        :worst_pool_cap_pct,
        :meili_mount_pct,
        :meili_snapshot_count,
        :meili_usedbysnapshots_bytes,
        :meili_recv_snapshot_count,
        :meili_recv_newest_hwm,
        :archives,
        :newest_archive_name,
        :newest_archive_at,
        :archives_error,
        :pgbouncer,
        :pgbouncer_client_pct,
        :pgbouncer_clients,
        :pgbouncer_max_client_conn,
        :updates,
        # B-1479/B-1478: inventory for hosts with no fusebox RPC.
        :packages,
        :python_packages,
        :os_release,
        :kernel_stale,
        :reboot_required,
        :server_id
      ]

      upsert? true
      upsert_identity :unique_server

      upsert_fields [
        :collected_at,
        :pools,
        :datasets,
        :mounts,
        :volumes,
        :meili,
        :meili_recv,
        :services,
        :failed_units,
        :running_units,
        :control_plane_edge,
        :edge_healthy,
        :worst_pool_cap_pct,
        :meili_mount_pct,
        :meili_snapshot_count,
        :meili_usedbysnapshots_bytes,
        :meili_recv_snapshot_count,
        :meili_recv_newest_hwm,
        :archives,
        :newest_archive_name,
        :newest_archive_at,
        :archives_error,
        :pgbouncer,
        :pgbouncer_client_pct,
        :pgbouncer_clients,
        :pgbouncer_max_client_conn,
        :updates,
        # B-1479/B-1478: inventory for hosts with no fusebox RPC.
        :packages,
        :python_packages,
        :os_release,
        :kernel_stale,
        :reboot_required,
        :server_id
      ]
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :server_name, :string do
      allow_nil? false
      public? true
    end

    attribute :collected_at, :utc_datetime do
      public? true
    end

    # Structured sections, as posted by Fusebox.HostFacts.collect/0.
    attribute :pools, {:array, :map} do
      default []
      public? true
    end

    attribute :datasets, {:array, :map} do
      default []
      public? true
    end

    attribute :mounts, {:array, :map} do
      default []
      public? true
    end

    # B-872: per-zvol ext4 superblock health, so a corrupt sidecar scratch is
    # visible without entering the guest. `[%{device, state, error_count,
    # healthy?}]` — read host-side with `dumpe2fs -h`, which needs no mount.
    attribute :volumes, {:array, :map} do
      default []
      public? true
    end

    attribute :meili, :map do
      default %{}
      public? true
    end

    # B-833: the RECEIVE side of meili replication.
    #
    # `meili` above describes the live dataset. On a SERVING host that is a clone
    # activation destroys and re-creates on every adoption, so it holds no
    # snapshots — several hosts reported `snapshot_count: 0, newest_hwm: null`
    # and read as "replication is not happening here" while it ran fine into
    # `rpool/meili_recvbase`, a dataset this feed never mentioned. That blind spot
    # is why an enqueued-task count got used as a replication proxy instead.
    #
    # `newest_hwm` here is the newest snapshot the host HAS; `meili.newest_hwm` is
    # (on a builder) the newest it made. Paired with the adopted hwm from
    # `IndexReplicaState`, this is the promotion gap `MeiliActivationLag` alerts on.
    #
    # Empty on a host with no recv base (a builder, or meili not on ZFS) — absence
    # stays absence rather than becoming a zero that reads as "received nothing".
    attribute :meili_recv, :map do
      default %{}
      public? true
    end

    # B-698: host systemd state. `services` is the raw section as posted
    # (`failed_units` + per-unit `units` ActiveState); `failed_units` is lifted
    # out as a top-level array so a rule can filter without walking the map.
    attribute :services, :map do
      default %{}
      public? true
    end

    attribute :failed_units, {:array, :string} do
      default []
      public? true
    end

    # B-836: the FULL running-service inventory, each entry `%{"unit" =>,
    # "fragment_path" =>}`. `units` above can never answer "what is running here
    # that nobody declared?" — since B-824 its watch-list comes FROM the
    # declarations, so by construction every unit it sees is declared and the
    # residue is always empty. Not because the answer is empty; because the feed
    # cannot express it.
    #
    # `[]` means the host did not report the section (an older fusebox, or the
    # scan failed) — which is UNKNOWN, and `UndeclaredUnit` stays silent rather
    # than concluding the host runs nothing.
    attribute :running_units, {:array, :map} do
      default []
      public? true
    end

    # B-698 box 3: does this host's fc-bridge :443 control-plane hairpin actually
    # ANSWER? Unit state alone cannot prove it — haproxy can be `active` with the
    # frontend unbound or every backend down. `edge_healthy` is nil when the host
    # doesn't report the probe at all (older fusebox), which must NOT read as a
    # failure.
    attribute :control_plane_edge, :map do
      default %{}
      public? true
    end

    attribute :edge_healthy, :boolean, public?: true

    # B-840: the newest OFFSITE archive, as last scanned on the host. `%{}` means
    # this host does not report archives at all — which is NOT "there are no
    # archives", and the rule keeps the two apart. A scan that could not reach
    # Tarsnap RETAINS the previous `newest_*` and sets `error`, so a network blip
    # can never erase a known-good answer nor render as "backups are fine".
    attribute :archives, :map do
      default %{}
      public? true
    end

    # B-1004: PgBouncer client-slot usage — `%{port, clients, max_client_conn,
    # client_pct}`. `%{}` means this host reports no pooler (the db voter), which is
    # NOT "a pooler at 0%"; the rule keeps the two apart.
    #
    # Counted from OUTSIDE the pooler on purpose. `max_client_conn` is a hard
    # wall: past it every new client is refused, live replicas cannot get a
    # connection, and /health blocks until HAProxy times it out (a compute host hit
    # 1000/1000 on 2026-08-08 → app.example.com 503). `SHOW POOLS` cannot diagnose
    # it, because at the ceiling you cannot connect to ask.
    attribute :pgbouncer, :map do
      default %{}
      public? true
    end

    # B-1063: pending-update / reboot-required state. `unattended-upgrades`
    # installs; nothing on this fleet reboots, so installed and ACTIVATED fixes
    # drift apart with nothing measuring the gap. a compute host ran 7.0.0-22 for 83
    # days with -30 on disk and died of a kernel bug in the swap-cgroup teardown
    # path; the reset that recovered it was also the kernel upgrade. Every other
    # host was behind at that moment too.
    attribute :updates, :map do
      default %{}
      public? true
    end

    # B-1479: the installed-package inventory, for hosts that CANNOT be reached
    # by the fusebox RPC `HostPackageScan` normally uses.
    #
    # the db voter is a db_voter — a PG replica, a raft vote and every offsite backup
    # — and runs no fusebox, so `scannable?/1`'s `"fusebox" in caps` filter
    # excluded it from vulnerability scanning entirely. It carried the SAME
    # vulnerable python-pip as several hosts and raised nothing, because silence and
    # health are the same shape. The project nodes had the same gap and worse
    # exposure: Ubuntu on the public internet driving a headed browser.
    #
    # Both already POST here every two minutes (B-822's host_facts_reporter), so
    # this reuses a path that exists and is trusted rather than adding an SSH
    # inventory to ops_center, which is what B-1479 originally proposed.
    #
    # `%{source_package => source_version}`, matching what
    # `Fusebox.HostPackages.inventory/0` returns, so the scan's matching logic
    # is identical whichever transport supplied it.
    #
    # ~17 KB for the db voter's 608 source packages, rewritten on every report. That
    # is deliberate: gating on change would make an ABSENT key mean "unchanged"
    # rather than "none", and this programme has repeatedly been bitten by
    # absent reading as empty (B-1479, B-1482, B-1486). A cheap unambiguous
    # write beats a clever ambiguous one.
    attribute :packages, :map do
      default %{}
      public? true
    end

    # B-1478: the pip stack under /usr/local, which dpkg cannot see. Same
    # shape, same reasoning; kept separate because the two are matched against
    # DIFFERENT feeds (Ubuntu USN/OSV vs OSV PyPI) and collapsing them would
    # judge each against the wrong one.
    attribute :python_packages, :map do
      default %{}
      public? true
    end

    # B-1479: `%{"codename" => "resolute", "version_id" => "26.04"}`.
    #
    # Needed because the advisory feed is chosen BY RELEASE — OVAL is published
    # per codename, and OSV keys Ubuntu by version_id (B-1477). A host that
    # reports packages without saying which release they belong to cannot be
    # scanned at all: guessing the release would check the wrong feed and report
    # a clean host, which is the failure `HostPackageScan` aborts on for exactly
    # this reason.
    #
    # Its own attribute rather than smuggled into `updates`: that map is the
    # patch-currency picture, and overloading it would make two unrelated
    # concerns share a shape that neither owns.
    attribute :os_release, :map do
      default %{}
      public? true
    end

    # Derived scalars (computed at ingest) — the two failure classes, cheap to
    # filter / alert on without walking the arrays above.
    attribute :worst_pool_cap_pct, :integer, public?: true
    attribute :meili_mount_pct, :integer, public?: true
    attribute :meili_snapshot_count, :integer, public?: true
    attribute :meili_usedbysnapshots_bytes, :integer, public?: true
    # B-833: receive-side scalars, so a rule/filter need not walk `meili_recv`.
    attribute :meili_recv_snapshot_count, :integer, public?: true
    attribute :meili_recv_newest_hwm, :string, public?: true
    # B-840: lifted out of `archives` so the rule reads columns, not a map.
    attribute :newest_archive_name, :string, public?: true
    attribute :newest_archive_at, :utc_datetime, public?: true
    attribute :archives_error, :string, public?: true
    # B-1004: lifted out of `pgbouncer` so the rule and `host_facts` filters read
    # a column rather than walking a map. nil = this host reports no pooler.
    # Derived from `updates`, so a rule can filter without walking the map.
    # `kernel_stale` is deliberately NULLABLE: nil means the host could not
    # determine one side of the comparison, and "I could not tell" must never be
    # stored as "up to date" (the B-147 lesson).
    attribute :kernel_stale, :boolean, public?: true
    attribute :reboot_required, :boolean, public?: true

    attribute :pgbouncer_client_pct, :integer, public?: true
    attribute :pgbouncer_clients, :integer, public?: true
    attribute :pgbouncer_max_client_conn, :integer, public?: true

    timestamps()
  end

  relationships do
    belongs_to :server, OpsCenter.Domain.Server
  end

  identities do
    identity :unique_server, [:server_name]
  end
end

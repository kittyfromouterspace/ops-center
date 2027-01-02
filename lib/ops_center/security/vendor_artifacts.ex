defmodule OpsCenter.Security.VendorArtifacts do
  @moduledoc """
  B-1483: the artifacts we install by URL, and where to ask about them.

  ## The layer no feed reaches

  `HostPackageScan` covers dpkg, `GuestPackageScan` covers apk, and
  `DepPackageChecker` covers Hex and npm. Between them they miss everything the
  fleet installs with `get_url`, `unarchive`, `podman pull` or asdf — which is
  most of what actually serves traffic: Firecracker, Meilisearch, VictoriaLogs,
  Tarsnap, and the Erlang/Elixir/Node toolchain that compiles every
  release we ship. (CouchDB was in this list until B-3217 removed the unused
  service from the stack entirely.)

  Eight artifacts, pinned in `infrastructure/roles/*/defaults/main.yml`, and
  until this module the pin WAS the entire inventory: written once, never
  compared to anything. Measured on 2026-09-10, the pins were 8 (firecracker),
  5 (victorialogs) and 41 (meilisearch) minor versions behind upstream.

  Falco already has this shape, bespoke, in `FalcoCurrencyCheck` — whose
  moduledoc states it exactly: *"fetch an upstream feed, compare it to an
  installed inventory, raise a finding, resolve it when the gap closes."* Falco
  got a job of its own; the other nine got nothing. This is that job's shape,
  generalised over a declaration instead of hard-coded per artifact.

  ## Two questions, two sources

  Freshness and vulnerability are different questions and neither implies the
  other. `victorialogs` is five minors behind with **zero** advisories; a
  package can equally be current for its pocket and carry an unfixable CVE
  (`python-pip`, B-1482). So each entry names both, and either may be `:none`
  when no machine-readable source exists.

    * `:upstream`  — where "is there a newer one" is answered.
    * `:advisories` — where "does what we run have a known flaw" is answered.

  Measured coverage, 2026-09-10 (see `test/.../vendor_artifacts_test.exs`):

      OSV crates.io    firecracker, meilisearch  -> 0   (release binaries are
                                                         not published crates)
      OSV Go           VictoriaLogs              -> 0   (module path resolves)
      GitHub advisories firecracker              -> 2
      GitHub advisories VictoriaMetrics          -> 3   (NOT VictoriaLogs —
                                                         separate product, own repo)

  That last line is why `advisories` is declared per artifact rather than
  derived from the repo name: VictoriaLogs and VictoriaMetrics share an
  organisation and a naming convention, and reading VictoriaMetrics' three
  advisories as VictoriaLogs' would have been a confident false positive.

  ## `in_execution_path?`

  Firecracker ships `jailer` alongside `firecracker`, and jailer 1.8.0 is
  affected by GHSA-36j2-f825-qvgc (arbitrary host file overwrite via symlink,
  `< v1.13.1`). But Fusebox launches `firecracker` directly — measured on
  a compute host: **0 jailer processes, 6 firecracker processes** — so the vulnerable
  binary is on disk and never invoked.

  That is a real distinction and it must not be lost: "we ship a vulnerable
  binary we never run" and "we run a vulnerable binary" deserve different
  urgency. Anything marked `in_execution_path?: false` is still reported —
  it is still installed, and a future change could start invoking it — but the
  finding says so, so nobody pages at 3am for a binary with no callers.

  ## The pin is declared here AND in Ansible, and that is a hazard

  `declared_version` duplicates `infrastructure/roles/*/defaults/main.yml`.
  Duplication that can drift silently is exactly the failure this programme
  keeps finding, so it is fenced rather than trusted:
  `vendor_artifacts_test.exs` parses the real Ansible defaults and fails if any
  entry disagrees. The gate's precommit profile then keeps them in step.

  A better answer is to report the version each host actually has, rather than
  the version we believe it has — pin-versus-installed drift is its own blind
  spot. That needs a fusebox-side inventory and is deliberately not in this
  change; the test is what makes the interim honest.
  """

  @typedoc "Where 'is there a newer version' is answered."
  @type upstream :: {:github_releases, String.t()} | {:url, String.t()} | :none

  @typedoc "Where 'does what we run have a known flaw' is answered."
  @type advisories :: {:github_advisories, String.t()} | {:osv, String.t(), String.t()} | :none

  @type artifact :: %{
          optional(:advisory_package) => String.t(),
          # B-3232: compare currency within a pinned major line (LTS) rather
          # than against whatever major upstream currently publishes.
          optional(:track) => {:major, pos_integer()},
          # B-3232: an operator hold on an upgrade, with the date it comes up
          # for review again. Declared data, not a silent exclusion.
          optional(:hold) => %{reason: String.t(), review_by: Date.t()},
          name: String.t(),
          declared_version: String.t(),
          ansible_var: String.t(),
          upstream: upstream(),
          advisories: advisories(),
          in_execution_path?: boolean(),
          note: String.t()
        }

  @artifacts [
    %{
      name: "firecracker",
      declared_version: "1.17.0",
      ansible_var: "firecracker_version",
      upstream: {:github_releases, "firecracker-microvm/firecracker"},
      advisories: {:github_advisories, "firecracker-microvm/firecracker"},
      advisory_package: "Firecracker",
      in_execution_path?: true,
      note:
        "The hypervisor every guest runs under. Its sibling `jailer` ships from the same " <>
          "release and IS affected by GHSA-36j2-f825-qvgc (< v1.13.1), but Fusebox invokes " <>
          "firecracker directly — 0 jailer processes on server4 — so that advisory is on a " <>
          "binary with no callers. The high-severity GHSA-776c-mpj7-jm3r needs >= 1.13.0 and " <>
          "does not reach 1.8.0."
    },
    %{
      name: "guest_kernel",
      declared_version: "6.18.56",
      ansible_var: "firecracker_kernel_version",
      # The firecracker-ci S3 bucket is listable XML, but the checker has no S3
      # reader and its two feed shapes do not span it; declaring a pseudo-feed
      # would fail every run forever (the lesson from the removed CouchDB
      # entry). :none keeps the gap
      # honest until a reader exists.
      upstream: :none,
      # Linux security fixes ship as kernel releases on the S3 mirror itself;
      # there is no machine-readable stream GitHub advisories could serve, and
      # GitHub advisories for the firecracker REPO (used above) do not track
      # guest-kernel releases.
      advisories: :none,
      in_execution_path?: true,
      note:
        "The kernel every VM boots (single shared /var/lib/firecracker/images/vmlinux). " <>
          "5.10.225 LTS goes EOL December 2026 — B-2371 moved the pin to 6.1.155 (same " <>
          "firecracker-ci reference pipeline) and gave it the sha256 + rollback-copy " <>
          "treatment the binary got in B-2274. B-2421 moved it to 6.18.56 (6.18 LTS, from a " <>
          "dated firecracker-ci prefix) for the CVE-2026-98432 fix, which the 6.1 CI line " <>
          "lacked. On an LTS " <>
          "horizon the bump cadence is calendar-driven, not feed-driven; with no advisory " <>
          "feed the currency gap must be watched by a human checklist until the S3 listing " <>
          "gets a reader."
    },
    %{
      name: "meilisearch",
      declared_version: "v1.12",
      ansible_var: "meilisearch_version",
      upstream: {:github_releases, "meilisearch/meilisearch"},
      # Not on crates.io as a library — the release binary is the artifact.
      advisories: {:github_advisories, "meilisearch/meilisearch"},
      in_execution_path?: true,
      # B-3232: upgrade deferred until the lakehouse migration is done
      # (operator decision 2026-10-26). Keep the hold on the record with a
      # review date rather than re-reporting "stale" every run.
      hold: %{
        reason: "Upgrade deferred until the lakehouse migration (decided 2026-10-26)",
        review_by: ~D[2026-12-01]
      },
      note: "Runs as a podman container (docker.io/getmeili/meilisearch). 41 minors behind on 2026-09-10."
    },
    %{
      name: "victorialogs",
      declared_version: "1.55.0",
      ansible_var: "victorialogs_version",
      # SEPARATE repo and product from VictoriaMetrics, despite the shared org.
      upstream: {:github_releases, "VictoriaMetrics/VictoriaLogs"},
      advisories: {:github_advisories, "VictoriaMetrics/VictoriaLogs"},
      in_execution_path?: true,
      note:
        "Zero advisories of its own as of 2026-09-10. VictoriaMetrics (different product, " <>
          "same org) has three — do not read those as this one's."
    },
    %{
      name: "tarsnap",
      declared_version: "1.0.40",
      ansible_var: "db_backup_tarsnap_version",
      # No GitHub releases; tarsnap publishes on its own site only.
      upstream: :none,
      advisories: :none,
      in_execution_path?: true,
      note:
        "The offsite backup client on server3. NO machine-readable feed exists — upstream " <>
          "publishes to tarsnap.com only. Declared anyway so the gap is visible rather than " <>
          "absent: an artifact nothing can check is a fact worth reporting, not omitting."
    },
    %{
      name: "erlang",
      declared_version: "28.5.0.11",
      ansible_var: "build_erlang_version",
      upstream: {:github_releases, "erlang/otp"},
      advisories: {:github_advisories, "erlang/otp"},
      advisory_package: "OTP",
      in_execution_path?: true,
      note:
        "asdf-installed on the build VM, so `apk info -v` cannot see it — this is the " <>
          "toolchain that compiles every release in the fleet, i.e. a supply-chain position " <>
          "over everything we deploy. Hex advisories cover LIBRARIES, not OTP itself. " <>
          "What SHIPS is each project's own `.tool-versions` (build_agent B-729); this pin is " <>
          "the build VM's bootstrap default — keep both at the same patched release (B-1614)."
    },
    %{
      name: "elixir",
      declared_version: "1.20.5-otp-28",
      ansible_var: "build_elixir_version",
      upstream: {:github_releases, "elixir-lang/elixir"},
      advisories: {:github_advisories, "elixir-lang/elixir"},
      advisory_package: "elixir",
      in_execution_path?: true,
      note: "asdf-installed on the build VM. Same supply-chain argument as erlang."
    },
    %{
      name: "nodejs-build",
      declared_version: "22.23.2",
      ansible_var: "build_nodejs_version",
      upstream: {:github_releases, "nodejs/node"},
      track: {:major, 22},
      # NOT {:github_advisories, "nodejs/node"} — that repo publishes ZERO
      # repository advisories (verified 2026-09-10) because Node ships security
      # releases through nodejs.org/en/blog/vulnerability instead. Declaring it
      # would return {:ok, []} on every run, which this job reads as "upstream
      # publishes none" and RESOLVES — a structural false all-clear on a runtime
      # with a busy CVE history. `:none` at least reports the gap honestly.
      advisories: :none,
      in_execution_path?: true,
      note:
        "The build VM's asset-compilation node. NOT an asdf download: setup-toolchain.sh " <>
          "installs Alpine's `apk nodejs` and every asdf nodejs version dir is a symlink to " <>
          "/usr/bin/node, so the pin is a LABEL — the running binary is whatever the Alpine " <>
          "branch ships (verified 2026-09-30: Alpine 3.21 nodejs-22.23.2-r0). Upgrade lever " <>
          "is `apk upgrade nodejs` on the build VM; keep this pin equal to `node --version` " <>
          "there. No API advisory feed — nodejs.org publishes security releases as blog posts."
    },
    %{
      name: "asdf",
      declared_version: "v0.15.0",
      ansible_var: "build_asdf_version",
      upstream: {:github_releases, "asdf-vm/asdf"},
      advisories: {:github_advisories, "asdf-vm/asdf"},
      in_execution_path?: false,
      note:
        "Installs the toolchain; not itself in the serving path. Marked out-of-path so a " <>
          "finding here reads as maintenance rather than exposure."
    }
  ]

  @doc """
  Every declared vendor artifact.

  Deliberately NOT including `falco` (owned by `FalcoCurrencyCheck`, B-1444),
  `haproxy` (apt, so `HostPackageScan` has it), `firecracker_alpine_version`
  (the guest base, covered by `GuestPackageScan`) or `fusebox` (we build it —
  its dependencies are covered by `DepPackageChecker`, and there is no upstream
  release to be behind).
  """
  @spec all() :: [artifact()]
  def all, do: @artifacts

  @doc "Artifacts that have at least one machine-readable source to consult."
  @spec checkable() :: [artifact()]
  def checkable do
    Enum.reject(@artifacts, &(&1.upstream == :none and &1.advisories == :none))
  end

  @doc """
  Artifacts with no feed at all.

  Public and named because this set must stay VISIBLE. An artifact nothing can
  check is the same class of gap as B-1433's duckdb: the danger is not that it
  is unchecked, it is that being unchecked looks identical to being clean.
  """
  @spec unfeedable() :: [artifact()]
  def unfeedable do
    Enum.filter(@artifacts, &(&1.upstream == :none and &1.advisories == :none))
  end

  @doc """
  Every `{artifact_name, axis}` pair that NO source can answer.

  Coarser visibility is not enough here. `unfeedable/0` only catches artifacts
  missing BOTH sources, so an artifact with a working freshness feed and no
  advisory feed — every `nodejs` entry — would vanish from the gap report while
  being half-unchecked.

  That distinction is the whole reason this function exists. `nodejs/node`
  publishes zero repository advisories, so declaring GitHub as its advisory
  source would have returned `{:ok, []}` forever, which the checker reads as
  "upstream publishes none" and RESOLVES. A silent false all-clear on the
  runtime that drives a headed browser against hostile sites is exactly the
  failure this programme keeps finding (B-1479, B-1482, B-1486) — so the axis is
  declared `:none` and reported as an admitted gap instead.
  """
  @spec unchecked_axes() :: [{String.t(), :currency | :advisory}]
  def unchecked_axes do
    Enum.flat_map(@artifacts, fn a ->
      currency = if a.upstream == :none, do: [{a.name, :currency}], else: []
      advisory = if a.advisories == :none, do: [{a.name, :advisory}], else: []
      currency ++ advisory
    end)
  end

  @doc "One artifact by name, or nil."
  @spec fetch(String.t()) :: artifact() | nil
  def fetch(name), do: Enum.find(@artifacts, &(&1.name == name))
end

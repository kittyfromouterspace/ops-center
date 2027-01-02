# B-91: move the toolchain to patched OTP releases

## Why

The vendor check reports 19 published OTP advisories against the build
default (erlang 28.5.0.8), worst critical. What ships is each repository's
`.tool-versions`, and those are behind too:

| Repository | Today | Target |
| --- | --- | --- |
| host agent | 28.5.0.8 | 28.5.0.11 |
| core, builder, runtime, agent add-on | 29.1.2 | 29.2 |
| build default (role, playbooks, `Release` env, vendor catalogue) | 28.5.0.8 | 28.5.0.11 |

One advisory is exposed today: GHSA-7mff-v332-665j (a TLS 1.2 client
completes a handshake without a server certificate) on the host agent, whose
calls to the control plane go through `:httpc`. It is fixed from 28.5.0.9.
All other open advisories are fixed in 28.5.0.10 and 29.2.

## Version choice

- **28 line: 28.5.0.11.** The newest patch release; it contains 28.5.0.10,
  which fixes everything open on that line.
- **29 line: 29.2, not 29.2.1.** The builder bootstrap uses a published
  toolchain image that must match the Alpine release of the runtime base
  image. An image for 29.2 exists on that Alpine release; one for 29.2.1 does
  not. 29.2 fixes everything open on the 29 line. Move to 29.2.1 when the
  base image moves.
- Elixir stays where it is (1.20.5 and 1.19.6): its precompiled builds are
  per OTP major, not per patch.
- The host agent stays on the 28 line. Moving it to 29 is a larger change
  (Elixir 1.19 to 1.20 for that repository) and is not needed to close the
  advisories.

## Changes

Core:

1. `.tool-versions`: erlang 29.2.
2. Build default to 28.5.0.11, in every place that carries it:
   `roles/build_container/defaults/main.yml`, `files/init-extra.sh`,
   `playbooks/provision-build-vm.yml`, `refresh-build-agent-env.yml`,
   `update-build-agent-env.yml`, `lib/ops_center/release.ex`,
   `lib/ops_center/security/vendor_artifacts.ex`.
3. Builder bootstrap image tag to `1.20.5-erlang-29.2-alpine-3.21.9`.
4. Example inventory `erlang_version` to 29.2; runbook examples follow.
5. `docs/upgrading.md`: a "Next release" note (see below).

Host agent, builder, runtime, agent add-on: `.tool-versions`, plus the
places in code and tests that name the default version (builder
`build_pipeline.ex`; agent add-on `provisioner.ex`, `setup-toolchain.sh`,
the benchmark command).

## Tests

- An existing test already holds the vendor catalogue to the role default.
  A new test in core holds every other copy of the build default (the
  `Release` env, `init-extra.sh`, the three playbooks) to the role default
  too, for erlang and elixir. Written first; it must pass before and fail
  when one copy is bumped alone.
- Each repository's full gate runs on the new OTP before merge.

## Upgrade note for operators

- A build VM fetches or compiles an OTP release the first time a project
  pins it. The first build after this release takes longer (an OTP compile
  where no precompiled build exists).
- After the rollout, run the build-agent environment playbook so the build
  default follows; until then the vendor check keeps naming the old default.
- No migration, no configuration change.

## Not in this change

- The vendor check's range handling and its blindness to what the releases
  really ship (B-92).
- Moving the host agent to the 29 line.

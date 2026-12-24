# B-5262: environments phase 3, promote to live

Part of the B-5259 design (`docs/plans/environments-design.md`). Stacked on
B-5261 (go live).

## Goal

Live runs a build that test has already run. Moving live to a newer (or an
older, as a rollback) build is one approved step.

## Steps (tests first for each)

1. `OpsCenter.Environments.Promote`:
   - `candidates(live)`: test's ready builds that converged on test (the swap
     ledger: a `swap_attempts` row with outcome `:converged`), newest first.
     A build that was only built, or rolled back everywhere, is not offered.
   - `drift(live)`: config keys and secret bindings test has and live lacks,
     and live bindings that are still inactive. Platform secrets are created
     per project and don't count. A missing or inactive binding blocks.
   - `request(live, version | nil, actor)`: files one approval-only
     `promote_to_live` proposal; the default version is test's newest
     candidate. Ops Center authors it and records the requester, as for go
     live (owner decision 2026-12-23). A newer request replaces a waiting one.
   - `apply_approved/0`: for each proposal a **person** approved, copy the
     build row to live when it isn't there yet (as
     `MirrorArtifactToDependents` does for new builds) and repin live's
     intent to it. Run by the environments worker every minute.
2. MCP: `promote_to_live(project, version?)` files the proposal (operator
   write tool, like the other environment tools).
3. UI: a Promote panel on `/missions/:slug/environments` for a linked pair:
   the candidates with the live one marked, the drift, and a Promote button
   per version (rollback = promote an older one). The "LIVE IS BEHIND TEST"
   badge links there.

## Decisions during the build

- The Promote panel sits on the environments page rather than the mission
  page's VERSIONS tab (mission_live is ~4,500 lines); the switch's "live is
  behind" badge links there for operators.
- `promote_to_live` is both an operator MCP tool (it files the request) and
  an approval-only proposal tool (its approval is what applies it).
- `MirrorArtifactToDependents.mirror_to/3` is now public: a promote copies
  a build test made before the pair was linked.

# B-5229: show the running release in the sidebar

## Goal

Operators can see which release the Ops Center they are looking at runs,
without asking the release channel: `v1.1.33 · 9c46699f` under the operator
block in the sidebar footer.

## Why not the app version

`Application.spec(:ops_center, :vsn)` is `0.1.<commit epoch>` (mix.exs
`version/0`), not the release tag. `/api/v1/release` is the channel's last
finished rollout, which need not be what this VM runs.

## Design

- `OpsCenter.RunningVersion`
  - The running artifact's short hash (12 hex): `ARTIFACT_HASH`, otherwise
    `RELEASE_NODE` `<slug>_<hash12>@ip`. This is the same derivation as
    `OpsCenter.VictoriaLogs.Logger`.
  - The ops_center `BuildArtifact` whose `artifact_hash` starts with it gives
    `release_tag` and `source_ref`.
  - `label/1` (pure) maps the result to text:
    - tag and commit: `v1.1.33 · 9c46699f`
    - commit only: `9c46699f`
    - artifact only: `artifact f57d0e03452e`
    - nothing: `dev`
  - `current/0` caches the result in `:persistent_term` for 5 minutes, so a
    render costs no query. Lookup errors give the artifact-only or `dev`
    label and never break the layout.
- The layout's sidebar footer shows the label under the operator block,
  only for a signed-in user. The tooltip shows the artifact hash.

## Tests first

- `label/1` for each shape.
- `resolve/1` against a BuildArtifact row: tagged, untagged, unknown hash.
- Short-hash derivation from the env (`ARTIFACT_HASH` and `RELEASE_NODE`).
- The layout renders the label for a signed-in user.

## Out of scope

- Showing other projects' versions (the project pages already show
  artifacts).

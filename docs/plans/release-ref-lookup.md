# Ansible takes the release from the installation, with a downgrade guard

## Problem
`ops_center_release_ref` in the inventory names the release Ansible builds and
deploys the platform from (fusebox source, builder, self-deploy, first install).
The release channel rolls out new releases without touching the inventory, so
the pin lags. An Ansible run with a lagging pin quietly puts an older host agent
or control plane back: Ansible and the reconciler then work against each other.
Moving the pin by hand after every release is toil that gets forgotten.

## Change
1. **`GET /api/v1/release`** (API key, read policy of `ReleaseCandidate`: admin
   or fleet operator): the last release the channel finished rolling out
   (`state == :done`, latest `finished_at`), as `{"release": "vX.Y.Z",
   "finished_at": ...}`. 404 with `{"release": null}` when there is none (a
   platform installed by Ansible only).
2. **Role `release_ref`**: asks that endpoint once per run
   (`ops_center_url`, token `ops_center_release_api_token`), compares with the
   optional pin (`ops_center_release_pin`, or a legacy `ops_center_release_ref`
   from the inventory) and sets `ops_center_release_ref` for the run:
   - live only → live;
   - pin only (no URL/API key configured, or 404: nothing rolled out yet) → pin;
   - URL and key configured but no answer → **fail**, unless
     `ops_center_release_offline=true` (then the pin): an outage must not
     quietly bring the stale pin back;
   - pin older than live → **fail** (downgrade), unless `ops_center_allow_downgrade=true`;
   - pin newer than live → pin (an explicit upgrade ahead of the channel);
   - neither → fail.
   The tag must look like `vX.Y.Z`; its signature is checked later as before.
3. Every role and playbook that reads `ops_center_release_ref` runs
   `release_ref` first.

## Tests
- Controller: latest done release; rolled-back/open candidates ignored; 404
  without one; 403 for a plain member; 401 without a key.
- Role decision table (`infrastructure/tests/release_ref.yml`, local, no host):
  every row above, including the downgrade failure and its override.
- Static: every consumer of `ops_center_release_ref` includes `release_ref`.

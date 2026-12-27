# B-54: `scripts/gate-claim`, gates run by the agent harness

## Why

Every session runs `scripts/quality.sh gate` on one workstation. Several at
once mean load timeouts, a shared lock, and merge freezes. ops-center-agent
already runs gates on request (`POST /api/gate_claims`): it checks out the
exact commit, runs the repository's own gate, and posts
`ops-center/quality-gate` as a GitHub App. Since ops-center-agent #3 a claim
may say `local_status: "none"`: no local gate at all.

## What

`scripts/gate-claim` (bash, jq, curl), run from any checkout of a repository
the agent gates:

- `--harness-only`: claim without a local gate (`local_status: "none"`).
- Default: reuse this commit's green local report (or run the gate), then
  claim `local_status: "ok"` with the test count, as the earlier private script did.
- `--no-wait`: submit and return. Otherwise poll
  `GET /api/gate_claims/<project>/<sha>` until the harness answers, and exit
  0 only when it's green.
- `--project <slug>` (or `GATE_CLAIM_PROJECT`): the agent's project name for
  this repository. The default is the origin repository's name.
- `OPS_CENTER_AGENT_URL`: where the agent's API is. There's no default
  (core names no fleet).
- `OPS_API_KEY`: the caller's ops-center key (`X-OpsCenter-Key`); the agent
  resolves it to a person. It's never echoed.
- It refuses a dirty tree, a detached HEAD, the default branch, and an
  unpushed HEAD.

## Tests first

`test/scripts/gate_claim_test.exs`: a throwaway repo with a bare origin and
a fake `curl` on PATH that records requests and answers from fixtures.
- `--harness-only` claims the pushed HEAD with `local_status: "none"`, no
  test count, and the key header; it exits 0 when the claim is done and ok.
- A red harness verdict exits 1 with the reason.
- An unpushed HEAD and a dirty tree are refused before any request.
- A missing URL or key is refused.

# B-5261: environments phase 2: go live, and add a test environment

Part of B-5259 (design: `docs/plans/environments-design.md`). Stacked on
B-5260 (PR #123).

## Steps

1. **`OpsCenter.Environments.GoLivePlan`** (pure, from the test project and
   its bindings):
   - live slug: the test slug without a `_test`/`-test` suffix, otherwise
     `<slug>_live`;
   - domains: every name with a leading `test.` removed;
   - servers, memory, CPUs: test's (editable; a warning when two live
     instances share a server);
   - config: test's tier-3 config, with values naming a test domain rewritten
     to the live domain (and listed);
   - secrets: platform-generated bindings are left to provisioning; every
     other binding becomes a live binding under `service = <live slug>`,
     staged (inactive) until a person sets its value. A binding on a shared
     service (not the test slug) is kept shared only when `keep_shared` names
     it.
   - `AddTestPlan`: the reverse for a live-only project (`test.` prepended,
     one instance, test's own memory default).
2. **Request**: `Environments.request_go_live(plan, actor)` validates the plan
   and files an `AgentActionProposal` (`tool_name: "go_live"`, plan in
   `tool_args`). Nothing is created before approval.
3. **`GoLiveWorker`** (on dispatch, idempotent): creates the live project,
   config and staged bindings, links the pair (B-5260), then provisions
   (needs an open break-glass window; otherwise it stops with that message and
   can be retried). Reverse: `add_test`.
4. **`Environments.Checklist`**: every app secret bound and set, every domain
   resolving to the edges, a certificate for each, every instance healthy.
5. **Wizard** on the mission page (Go live → / Add test environment →):
   review the plan, edit domains/servers/memory/config, tick shared services,
   file the proposal; then the checklist.

## Tests first

Plan derivation (slug, domains, config rewrite, binding plan, warnings),
request validation and proposal shape, worker idempotency and refusals,
checklist verdicts, wizard flow (render, edit, submit → proposal).

## Decisions during the build

- **Who approves (owner, 2026-12-23): the requester may approve.** Ops
  Center authors the `go_live` proposal and records the requester in
  `tool_args.requested_by`, as it does for release rollouts, so one person
  can request and approve. Only a person's approval applies it; a policy
  auto-approval never does.
- Provisioning is not part of applying the proposal. It stays the existing
  break-glass step on the new project's mission page; the readiness
  checklist says so.
- The wizard lives on its own page, `/missions/:slug/environments`, not in
  the mission page. The switch's missing side links there for fleet
  operators, and an untagged project shows a small "set up test / live"
  link.

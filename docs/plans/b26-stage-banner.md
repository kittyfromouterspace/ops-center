# B-26 part B (core): every app knows whether it is a test site

Test sites run on copies of real data, and nothing tells a visitor, a
tester or a search engine that a site is a test. Part B of B-26 (Steve's
request) needs Ops Center to say which projects are test sites; the banner
itself lives in the runtime libraries.

## Rule

`OpsCenter.Projects.Stage`: only a project marked `:live`, or a platform
project (`system: true`), is production. `:test` and unset are test. Owner
decision 2026-12-24: unset counts as test, as the ticket asks, so real sites
must be marked live before the edge rule runs (top of the release notes).

## Change

1. `OPS_CENTER_STAGE` (`test` | `production`) in the base env of every
   stack, after `Project.config`, so config can't override it.
2. Edge: `HAProxyConfigSync` keeps `/etc/haproxy/stage-live.map`
   (`be_<slug> live`) current on every edge, both edge models. A failed
   project read syncs nothing (an empty map would noindex every site).
   `set_project_environment` syncs at once; the deriver re-syncs every tick.
3. Role: `ft_https` sets `X-Robots-Tag: noindex, nofollow` on responses
   from every `be_*` backend not in the map (`haproxy_test_noindex: true`).
   The map file is created empty by the role, like `cron-deny.map`.
4. UI: the project page header and /missions show LIVE, TEST,
   TEST · UNMARKED or PLATFORM.

## Tests first

`stage_test.exs` (rule, env on six stacks, map pairs, map in
desired_maps), `project_stage_badge_test.exs` (labels, list, header), and
the real-HAProxy edge test: a test backend answers with noindex, a live one
without (red against main's template).

## Decisions during the build

- Named `OPS_CENTER_STAGE`, like `OPS_CENTER_URL` and the other variables
  Ops Center sets; the ticket's `OPSCENTER_STAGE` was an example.
- Platform projects are production: Ops Center's own UI and the agents
  should not carry a TEST banner or noindex.
- The map is keyed by backend name, not host, so it needs no per-domain
  entries and covers add-on mounts too (their backends are `be_<slug>`).
- Live and unset projects no longer render identical env (a B-57 invariant);
  those tests now compare all keys but the stage.

## Not in this PR

- The banner, `[TEST]` titles and mail subjects: the runtime libraries
  (one piece per stack). Follow-up for the runtime session.
- "Not real data" wording once part A has run: needs part A.
- Part A, the anonymiser, in the mgmt repo.

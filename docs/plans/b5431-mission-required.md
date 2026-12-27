# B-5431: a mission is required on every new ticket

Branch `feat/b5431-mission-required`, stacked on `feat/b5425-inbox-page`.

## Why

A ticket with no mission is readable by every signed-in user and key (owner
decision 2026-12-27, `fix/b5423-no-mission-readable`). The mission is what
keeps a ticket private to its members, so a new ticket must name one.

## Rule

| Path | Rule |
|---|---|
| `create` (`create_backlog_item`, the form on the Backlog page, every internal caller) | `project_slugs` must name at least one existing mission. Several are accepted. |
| `submit` (`send_ticket`) | unchanged: exactly one mission, the caller's. |
| `update` | when `project_slugs` is given, a ticket that has a mission keeps at least one. Leaving `project_slugs` out changes nothing, and a ticket that has no mission stays editable. |
| `upsert` (the import path) | unchanged. |

The check is one validation, `OpsCenter.Planning.Validations.RequireMission`,
on the action, so it holds for callers that skip authorization too. The
error names the field: `project_slugs`.

A slug that names no mission is still ignored next to one that does (B-298);
if none of them exists the ticket is refused and the message lists them.

Existing tickets are not touched: no migration, no backfill.

## Callers inside the control plane

They file with no person choosing a mission, so they get a default: the
platform's own mission (`ops_center`, a system project, readable by platform
admins and staff only). `OpsCenter.Planning.Missions.for_filing/1` returns
the slugs given, or that default.

| Caller | Mission |
|---|---|
| `file_agent_finding` | new optional `project_slugs`; default the platform mission |
| `propose_optimization_mission` | new optional `project_slugs`; default the platform mission |
| incident review follow-ups | the platform mission (a follow-up carries incident detail; its `repo` field stays what names the code to change) |
| every other caller of `file_agent_finding` inside the control plane (rollback watch, reboot and restart campaigns, release rollout, deferrals) | the platform mission, through that tool's default |
| weekly scorer calibration | the platform mission |

On an install with no `ops_center` project and no slug given, the ticket is
still filed, with no mission, and a warning is logged
(`Missions.filing_opts/1`): a finding or a follow-up must not be lost over
this rule. Only code inside the control plane can do that; a tool or a form
cannot.

## Tests first

`test/ops_center/planning/backlog_mission_required_test.exs`: create without
a mission is refused (action, MCP tool, the form), with one or several it
succeeds, an unknown slug alone is refused, an existing no-mission ticket
loads and is editable, an update cannot remove the last mission, the
internal callers file under the platform mission.

## Docs

`tools/ops-planning/SKILL.md`, `docs/ticketing.md`, the tool descriptions.

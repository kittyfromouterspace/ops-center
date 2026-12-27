# B-5425: Inbox page, send-a-ticket form, assignee on the ticket page

Branch `feat/b5425-inbox-page`, stacked on `feat/b5424-inbox-mcp`.

## Goal

One place in the web UI for "what is waiting for me", for every role, read
from the same module as the MCP tool (`OpsCenter.Planning.Inbox`), so the
Backlog section, the Inbox page, the sidebar badge and Mission Control show
the same numbers.

## Pieces

| Piece | Where |
|---|---|
| "Waiting for you" function component: Questions and Assigned to you, with Accept, Decline (asks for a reason) and Hand on (pick a person) | `OpsCenterWeb.InboxComponents` |
| The events behind those buttons, shared by the pages that show the component | `OpsCenterWeb.Live.InboxActions` |
| `/inbox`: the component, a "Sent by me" tab and a "Send a ticket" form | `OpsCenterWeb.InboxLive`, open to every signed-in role |
| Backlog page: the same component at the top, compact, at most five rows per kind, "Open inbox" when there are more; `/backlog#waiting-for-you` keeps working | `BacklogLive` |
| Backlog list: assignee column and an "Assigned to" filter (anyone, me, nobody, a person) | `BacklogLive` |
| Sidebar: Inbox directly under Approvals, badge = questions + pending assignments | `Nav`, `Layouts`, `LiveUserAuth` |
| Mission Control "Needs you": "Questions for you" links to `/inbox`; new count "Tickets assigned to you" (pending only) | `MissionControl.Board`, `MissionControlLive` |
| Ticket page: requester, assignee (and agent), state; an admin, the requester and the assignee can change the assignee | `BacklogItemLive` |

## Decisions

- **The ticket page opens for anyone who can read the ticket.** Today it is
  for fleet operators only, so an Inbox row would lead a mission user to a
  page that sends them away. The read policy (B-5423) is the guard: a ticket
  the user may not read shows "not found". The Backlog list stays for fleet
  operators.
- **Who can be picked** for Hand on, "Send to" and the ticket page: the
  active members of the ticket's missions plus the platform admins, the list
  `list_assignees` returns. For a ticket with no mission a fleet operator
  picks from all active users, anyone else from the admins. The server still
  checks the assignee (`AssignmentStep`).
- **Missions offered in the form:** all missions for a fleet operator;
  otherwise those where the person is owner, admin or member. A viewer has
  none and sees a sentence instead of the form.
- **Comment box for the requester.** `comment_from_page` is allowed for the
  requester of the ticket as well as admins, the same rule as the MCP
  `comment_backlog`. Asking a named person stays for admins.
- **Counts:** `Inbox.counts/1`. A question on a ticket also assigned to the
  same person is one row under Assigned with a "question waiting" mark and
  counts once.
- **Ticket owner field in mission settings: not in this branch.** Mission
  settings live in `mission_live.ex`, which is being split (B-5394) and is
  free only for a "Send a ticket" button. The owner is set with the
  `set_ticket_owner` tool until then.
- **"Send a ticket" button on the mission page: not in this branch**, for
  the same reason. `/inbox?new=1&mission=<slug>` opens the form with the
  mission chosen, so the button is one link once the split has landed.

## Tests first

`test/ops_center_web/live/inbox_live_test.exs`: admin, user, mission user
(member), mission user (viewer); the four places agree for one person with
one question and one pending assignment; a mission user sees only their own
missions' tickets; accept, decline, hand on; send; the ticket page.

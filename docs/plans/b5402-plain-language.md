# B-5402: plain-language pass (glossary, label = title, no ticket ids)

Status: **approved 2026-12-26** (the owner accepted every recommendation;
the new page names Account, Alerts, Activity, Platform health and Audit are
final). Step 1 is in progress on this branch: `docs/glossary.md`,
`OpsCenterWeb.Labels`, `OpsCenterWeb.Nav.title/1` (sidebar label = page
title) and the guard test for the sidebar and page titles. The sweep of page
bodies is step 6.

Part of the UI review family (ui-review-2026-12). This plan owns the *words*;
B-5397 (navigation), B-5394 (mission page), B-5404 (Mission Control and
Drift) and B-5403 (components) use them. See "Order across the five" at the
end.

## Problem

Each concept has two or three names (VM is "Containers", "VM" and "units";
a server is "Nodes", "Bare-metal Nodes", "servers" and "Host"; a backup is
"Data Vaults" and "vault snapshots"; a deployment is "Strike Ops",
"Fabrication", "Build" and "Release"). Sidebar labels differ from page
titles ("Threat Detection" opens "Host Security", "Cost" opens "Cost
Allocation"). About 51 template lines show ticket numbers, raw atoms
(`needs_human`, `true_positive`) or internal names (ProjectIntent,
BuildArtifact). Twelve flashes are all-caps "X // y" strings. `page_header`
upcases names (hostnames, database names).

## Proposed glossary (one term per concept)

The left column is what the UI says from now on. "Retire" lists every
synonym that leaves user-facing text (code identifiers stay as they are).

| Concept | UI term | Retire from UI text | Note |
|---|---|---|---|
| A deployed application | **Mission** | project (in UI), Platform | API and MCP keep "project"; the glossary page says they are the same thing. **Decision 1.** |
| Physical or virtual machine running the host agent | **Server** | Node, Bare-metal Node, Host, Project Node | "host agent" stays as the name of the software. |
| A micro-VM running one replica | **VM** | Container, unit | |
| One running copy of a mission | **Replica** | instance | |
| Building a release artifact from a commit | **Build** | Fabrication | |
| Putting a build onto replicas | **Deployment** | Strike Op(s), Release (in this sense) | |
| A tagged OpsCenter platform version | **Release** | | Only for v1.1.x platform releases. |
| The version the reconciler aims for | **Desired version** | ProjectIntent, intent, desired state | |
| A built, content-addressed artifact | **Build** (noun) / **Build hash** | BuildArtifact, artifact (in UI) | |
| Desired vs observed differences | **Drift** | divergence (in UI) | |
| A PostgreSQL / MySQL / MariaDB / Redis instance or logical DB | **Database** | Datastore | Redis included. **Decision 2.** |
| A database snapshot | **Backup** | Data Vault, vault, vault snapshot | |
| An encrypted stored value | **Secret** | Crypto Key, stored key | |
| A secret or value given to a mission as an env var | **Environment variable** | binding, container binding, CONFIG | Code keeps ContainerBinding. |
| test / live copies of a mission | **Environment** (Test, Live) | stage (in UI) | |
| Application and system logs | **Logs** | Signal Intel, SIGINT, signal | |
| A structured diagnosis from log analysis | **Finding** | Structured Diagnostic Finding | |
| A failed health check or threshold | **Alert** | | |
| Correlated alerts that may need a person | **Situation** | | Bands get a legend (below). |
| A post-incident review | **Incident** | | |
| Something waiting for a person's yes | **Approval** | proposal (in UI) | |
| A person who signs in | **User** | Operator, personnel | |
| What a user may do | **Role** (Admin, User, Mission user) | Clearance | |
| Sign-in name | **Email** | Identity | |
| Secret the user types | **Password** | passphrase | |
| Ending the session | **Sign out** | Disconnect | "Disconnect GitHub" keeps "Disconnect". |
| Instance-wide settings page | **System settings** | Sys Config | Content of that page is B-5401's. |
| Personal sign-in, 2FA and API keys page | **Account** | Security (as page name) | Owned by the sign-in/account cluster; label only. **Decision 3.** |
| Host intrusion detection page | **Host security** | Threat Detection | |
| Per-mission cost page | **Cost** | Cost Allocation | |
| Backlog work item | **Ticket** | backlog (as a noun for one item) | |
| The ops agent's automatic verdict | **Agent verdict** | sage | "sage vs you" becomes "Agent verdict vs yours". |

## Rules

1. **Sidebar label = page title.** The `<.page_header>` title and the
   sidebar label are the same string, taken from one place
   (`OpsCenterWeb.Nav`). Routes keep their paths except where B-5397 merges
   pages; no route is renamed only for wording. **Decision 4** (alternative:
   rename routes too, e.g. `/cost-allocation` to `/cost`, with redirects).
2. **Sentence case for text.** Messages, flashes, buttons, empty states and
   headings are written in sentence case ("Mission not found."). Small
   section labels may still *look* uppercase through CSS (`uppercase`
   class), so the cyber look stays, but the source text is normal and
   copy/paste and screen readers get normal words. Flashes and messages are
   never uppercase.
3. **No "X // y".** The `//` separator goes from flashes, subtitles and
   empty states. Subtitles become one plain sentence or go away.
4. **Names are shown as typed.** `page_header` stops upcasing the title
   (hostnames, database and mission names). This is a change in
   `ops-center-ui` (see B-5403).
5. **No ticket ids, atoms or module names in rendered text.** Ticket numbers
   move into HEEx comments. Atoms go through a label function per enum
   (`needs_human` becomes "Needs a person", `true_positive` becomes "Real
   problem"). Internal names (ProjectIntent, BuildArtifact,
   `dispatch_approved_action`, Oban job names) are replaced by the glossary
   term or dropped.
6. **Every code, letter or band has a visible legend.** P1 to P4 situation
   bands, SLO letters A to F, backlog columns "I" and "C" (become "Impact"
   and "Complexity" headers, or a legend line), "mem PSI" (becomes "Memory
   pressure"). Emoji-only tiles get a text label; a `title` attribute alone
   is not enough.
7. **Empty states say what to do next and where.** "Deploy hardware to
   initialize" becomes "No servers yet. Add one with the host setup guide."
   with a link. (The action slot comes from B-5403; the first-run content is
   B-5395's.)

### Flash rewrite examples

| Today | Proposed |
|---|---|
| `INSUFFICIENT CLEARANCE // ...` | "You don't have permission to do that." |
| `NOT FOUND IN REGISTRY` | "Mission not found." (or the right noun) |
| `NOT PROVISIONED // Target servers not configured` | "This mission has no servers yet. Choose servers in Settings." |
| `PROJECTINTENT.REPLICA_SERVERS IS EMPTY` | "No servers are assigned to run this mission." |

All user-facing texts in this plan are drafts for the owner's review.

## Deliverables

1. `docs/glossary.md`: the approved table above (the plan's table moves
   there), linked from `docs/web-interface.md`.
2. A label module, `OpsCenterWeb.Labels`, with `status/1`, `role/1`,
   `band/1`, `environment/1`, the single place atoms become words.
3. Text changes, applied page by page together with B-5397, B-5394 and
   B-5404 where those touch the page, and in one sweep for the remaining
   pages.
4. A guard test, `test/ops_center_web/plain_language_test.exs`: renders
   every sidebar page as an admin and fails on a retired term (from the
   glossary's retire column), `B-\d+`, `ProjectIntent`/`BuildArtifact`, or
   an all-caps flash. Written first and red; it turns green as pages are
   converted.

## Tests first

- The guard test above (red on main today).
- `Labels` unit tests: every value of the enums used in templates has a
  label; unknown atoms fall back to a humanised string, never `inspect/1`.
- Nav test: each sidebar label equals the page's `page_header` title.

## Decisions for the owner

Decided 2026-12-26, all as recommended: Mission; Database; Account; labels
only, routes unchanged except where B-5397 merges pages; uppercase styling
may stay on small labels with sentence-case source text.

1. **Mission or Project** as the UI word. Recommendation: keep **Mission**
   (routes, sidebar and most pages already use it); the glossary notes that
   API/MCP say "project".
2. **Database or Datastore** for the umbrella (Postgres, MySQL, Redis).
   Recommendation: **Database**.
3. **Account** as the name of the personal `/security` page. That page
   belongs to the sign-in/account tickets; this plan only proposes the
   label.
4. **Labels only, or routes too.** Recommendation: labels only (no route
   churn), except where B-5397 merges pages.
5. Keep uppercase *styling* on small section labels (rule 2)?
   Recommendation: yes; text is sentence case, styling may stay.

## Order across the five

1. **B-5402 glossary** approved first: it fixes the words for everything
   else (this plan, deliverable 1 only).
2. **B-5403 step 1**: shared components in `ops-center-ui` (`page_header`
   without upcasing and with a breadcrumb slot, `<.time>`, table, button,
   status badge, `empty_state` action slot).
3. **B-5397** navigation and merged pages.
4. **B-5394** mission page.
5. **B-5404** Mission Control and Drift.
6. **B-5402 sweep** of the remaining pages; the guard test goes green.

Other sessions' tickets that touch the same files: B-5398 (role gating in
`nav.ex`), B-5395 (first-run and empty states), B-5401 (System settings
tabs). Wording only overlaps; their behaviour changes stay theirs.

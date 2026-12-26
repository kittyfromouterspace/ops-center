# Glossary

One word per concept in the web interface (B-5402). Use the **UI term** in
every label, title, message and empty state; the words in "Retire from UI
text" do not appear on a page. Code identifiers (modules, resources, routes,
the API and MCP tools) keep their names: the API says "project" where the UI
says "Mission", and `ContainerBinding` is what the UI calls an environment
variable.

Where the words live in code:

- `OpsCenterWeb.Nav.title/1`: the title of each core page, which is also its
  sidebar label.
- `OpsCenterWeb.Labels`: stored values (statuses, roles, environments,
  situation bands, ownership and verdicts) as words. Templates never show a
  raw atom or `inspect/1` output.

`test/ops_center_web/plain_language_test.exs` checks the sidebar and the page
titles against this page.

## Terms

| Concept | UI term | Retire from UI text | Note |
|---|---|---|---|
| A deployed application | **Mission** | project (in UI), Platform | API and MCP say "project"; it is the same thing. |
| Physical or virtual machine running the host agent | **Server** | Node, Bare-metal Node, Host, Project Node | "host agent" stays as the name of the software. |
| A micro-VM running one replica | **VM** | Container, unit | |
| One running copy of a mission | **Replica** | instance | |
| Building a release artifact from a commit | **Build** | Fabrication | |
| Putting a build onto replicas | **Deployment** | Strike Op(s), Release (in this sense) | |
| A tagged OpsCenter platform version | **Release** | | Only for v1.1.x platform releases. |
| The version the reconciler aims for | **Desired version** | ProjectIntent, intent, desired state | |
| A built, content-addressed artifact | **Build** (noun) / **Build hash** | BuildArtifact, artifact (in UI) | |
| Desired vs observed differences | **Drift** | divergence (in UI) | |
| A PostgreSQL / MySQL / MariaDB / Redis instance or logical DB | **Database** | Datastore | Redis included. |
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
| Personal sign-in, 2FA and API keys page | **Account** | Security (as page name) | The `/security` route keeps its path. |
| Host intrusion detection page | **Host security** | Threat Detection | |
| Per-mission cost page | **Cost** | Cost Allocation | |
| Backlog work item | **Ticket** | backlog (as a noun for one item) | |
| The ops agent's automatic verdict | **Agent verdict** | sage | "sage vs you" becomes "Agent verdict vs yours". |
| Page: open alerts and situations | **Alerts** | Command Center, Dashboard | Replaces `/dashboard` (B-5397). |
| Page: recent traffic, automation and changes | **Activity** | | Moved off Mission Control (B-5404). |
| Page: OpsCenter's own services (search index, crons, Fusebox peers) | **Platform health** | | Moved off Drift (B-5404). |
| Page: every operator action and every dispatched approval | **Audit** | Dispatch Audit | |

## Rules for user-facing text

1. **Sidebar label = page title.** The `<.page_header>` title and the
   sidebar label are the same string, taken from one place
   (`OpsCenterWeb.Nav`). Routes keep their paths except where B-5397 merges
   pages; no route is renamed only for wording.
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

## Situation bands

| Band | Word |
|---|---|
| P1 | Urgent |
| P2 | High |
| P3 | Medium |
| P4 | Low |

# B-5403: component consolidation (daisyUI rule, shared components, legibility)

Status: **approved 2026-12-26**, all recommendations accepted; scanline
overlay kept, reduced (lower strength, below dialogs, off under
`prefers-reduced-motion` and in the light theme). Steps 1 and 2 are on this
branch and on `ops-center-ui` branch `feat/b5403-components`. Core pins that
branch's commit for review; merging needs the `ops-center-ui` v1.2.0 tag
first.

Part of the UI review family (ui-review-2026-12). Words come from the B-5402
glossary; B-5397, B-5394 and B-5404 are the first users of these
components. See "Order across the five" at the end.

## What the code does today

Counts are over `lib/ops_center_web` on main (9cff2f7).

| Thing | Shared component | Raw / local |
|---|---|---|
| Tables | `<.table>` 0 uses | 49 raw `<table>` |
| Buttons | `<.button>` none exists in the UI library | 170 raw `<button>`, 153 `class="btn ...` |
| Inputs | `<.input>` 6 | 81 `<input>`, 22 `<select>` |
| Cards | `<.dossier_card>` 50 | 136 raw `cyber-card` |
| Status badges | `<.status_badge>` 12 | hundreds of raw `badge-*`; local `*_badge_class` helpers (`:draining` is info in one, warning in another) |
| Time | `Helpers.format_datetime` 7; `local_clock` unused | 53 `Calendar.strftime` (13 formats), ~35 private time helpers, some say UTC and some don't, none show local time |
| Text size | | `text-[0.55rem]` 26, `text-[0.6rem]` 18, `text-[0.65rem]` 5 |

Where components live:

- **`ops-center-ui`** (separate repo, `{:ops_center_ui, tag: "v1.1.0"}`):
  `core_components.ex` (flash, input, header, table, list, metric),
  `cyber_components.ex` (status_badge, page_header, dossier_card, tab_nav,
  empty_state, stat_card, ...), `layout_components.ex` (app shell, nav),
  `clock_components.ex` (local_clock). **ops-center-agent uses the same
  library**, so changes there reach the Agents pages too.
- **`lib/ops_center_web/components/ops_components.ex`** (local): five
  functions are imported. `server_card`, `vm_row` and `resource_allocation`
  have no callers; `deployment_progress` (2) and `step_tracker` (1) are
  used. Its `status_badge`, `page_header`, `dossier_card`, `tab_nav`,
  `empty_state` duplicate the library's.
- `assets/css/app.css` loads daisyUI as a plugin (themes off, own themes).
  `root.html.heex` adds a full-screen `#scanline-overlay` at z-index 9999.

## Decision A: daisyUI

AGENTS.md (line 39) says never use daisyUI, but daisyUI classes are the
design system in practice, including inside `ops-center-ui`.

**Recommendation: allow daisyUI as the base layer, used only inside shared
components.** Pages call `<.button>`, `<.badge>`, `<.table>`; the
components emit daisy classes. AGENTS.md is changed to say exactly that
(replace the "never daisyUI" line with: "daisyUI is the base for shared
components in ops-center-ui; pages use the components, not raw daisy
classes"). Replacing daisyUI would mean rewriting 500+ class uses for no
user-visible gain.

## Proposed shared components (in ops-center-ui 1.2.0)

| Component | Replaces | API sketch |
|---|---|---|
| `<.page_header>` | 7 hand-rolled headers, upcasing | `title` shown as typed (no `String.upcase`), optional `subtitle`, `:breadcrumb` slot (list of `{label, path}`), `:actions` slot; wraps on narrow screens |
| `<.button>` | raw `<button class="btn">` | `variant` (primary, secondary, danger, ghost), `size` (sm, md), `confirm` (see confirm dialog), `navigate`/`patch`/`href` renders a link with button look, `disabled_reason` (shown as tooltip when disabled; used by B-5398) |
| `<.table>` (exists, unused) | 49 raw tables | `rows`, `:col` slots with `label`, optional `hide_below={:md}` per column (responsive), `row_click`, `:empty` slot, zebra/compact variants |
| `<.field>` | raw inputs, selects, textareas | wraps `<.input>`: label, help text, error, sentence-case label (no uppercase tracking on form labels) |
| `<.filter_chips>` | 3 hand-rolled chip filters | `options`, `selected`, `param`; patches the URL |
| `<.confirm>` | `data-confirm` browser dialogs | modal with a sentence describing the effect, optional "type the name" for destructive actions (decommission) |
| `<.badge>` / `<.status_badge>` | raw badges, local `*_badge_class` | `status={atom}` mapped through **one status vocabulary** (below) to a tone; label from `OpsCenterWeb.Labels.status/1` (B-5402) |
| `<.time>` | `Calendar.strftime`, private helpers | `at={datetime}`, `format={:relative \| :datetime \| :date}`; renders `<time datetime="ISO">` with UTC text server-side, a hook rewrites to the viewer's local time; the tooltip always shows UTC; relative rolls over to days and dates ("3 days ago", then the date) |
| `<.empty_state>` | one uppercase line at 30% opacity | message (sentence case, readable contrast), `:action` slot (link or button). B-5395 fills the first-run content. |
| `<.dossier_card>` | 136 raw `cyber-card` | same API; labels 12px at /70 instead of 0.55rem at /60 |

### One status vocabulary

| Tone | Statuses |
|---|---|
| ok (success) | running, healthy, converged, ready, done, active, ok |
| in progress (info) | pending, queued, building, deploying, draining, swapping, provisioning |
| attention (warning) | degraded, drift, paused, soaking, stale, awaiting_approval |
| failed (error) | failed, down, critical, unreachable, rejected, error |
| neutral | unknown, stopped, none, archived |

`:draining` is "in progress". The map lives in one module; an unknown status
is neutral and logged once in dev.

## Legibility floor

- **Minimum text size 12px** (`text-xs`). `text-[0.55rem]`, `text-[0.6rem]`
  and `text-[0.65rem]` go, starting inside the shared components (dossier
  labels, subtitles, empty states), where they hurt most.
- **Contrast floor**: text at least WCAG AA (4.5:1 body, 3:1 for 18px+) in
  both themes. In practice: no text below `/70` on `base-content`; muted
  text uses a `text-muted` token defined per theme instead of opacity.
  Light-theme contrast was not measured in the review; it is measured in
  step 1 with the existing contrast check in `app.css`'s comments.
- **Scanline overlay**: `pointer-events: none` already; lower it below
  modals and toasts, and turn it off under `prefers-reduced-motion` and in
  the light theme. **Decision B**: keep it like that, or remove it.

## The gate

A new step in `scripts/quality.sh precommit`, `ui-lint`: greps
`lib/ops_center_web/live` and `components` for raw `<table`,
`Calendar.strftime`, `text-[0.5`, `text-[0.6`, raw `class="btn` and
`class="badge`. It is a **ratchet**: `.ui-lint-allow` lists today's
offenders per file with counts; a file may only go down. New files start
clean. When a count reaches zero the file leaves the list. (A Credo check
was considered; a grep ratchet is simpler and covers HEEx.)

## Steps

1. **ops-center-ui 1.2.0**: the components above, tests in that repo,
   `page_header` without upcasing. Release tag; core bumps the dependency.
   (ops-center-agent bumps separately, in its own change.)
2. **Core cleanup**: delete `server_card`, `vm_row`, `resource_allocation`
   and the shadowing local copies; move `deployment_progress` and
   `step_tracker` to the library or keep them local (they are core-only).
   Fix AGENTS.md. Add the `<.time>` hook to `app.js`. Add the `ui-lint`
   ratchet.
3. **Pages**, one PR per page or group, each lowering the ratchet: mission
   page with B-5394, Mission Control and Drift with B-5404, merged pages
   with B-5397, the rest afterwards.

## Tests first

- ops-center-ui: component tests for `page_header` (title not upcased,
  breadcrumb renders links), `<.time>` (ISO attribute, UTC tooltip, day
  rollover for relative), `<.status_badge>` (every vocabulary entry maps to
  its tone; `:draining` is info), `<.table>` (empty slot, hidden columns get
  the responsive class), `<.button confirm>`.
- Core: the `ui-lint` ratchet fails when a file's count goes up (a fixture
  file), passes when it goes down.

## Decisions for the owner

Decided 2026-12-26: A allow daisyUI inside shared components (AGENTS.md
corrected); B keep the overlay, reduced; C generic components in
`ops-center-ui`, core-only ones local; D local time with UTC on hover.

- **A.** Allow daisyUI inside shared components and fix AGENTS.md
  (recommended), or replace daisyUI.
- **B.** Scanline overlay: keep (reduced, off for reduced motion and light
  theme) or remove.
- **C.** Where components live: generic ones in `ops-center-ui` (shared
  with the Agents add-on, recommended) and core-only ones locally.
- **D.** Local time by default with UTC on hover (recommended), or UTC
  everywhere with the local time on hover.

## Order across the five

1. B-5402 glossary (words).
2. **This plan, steps 1 and 2** (components and the ratchet).
3. B-5397 navigation (uses the breadcrumb slot).
4. B-5394 mission page (first big page migrated to the components).
5. B-5404 Mission Control and Drift.
6. B-5402 sweep; remaining pages migrate under the ratchet.

B-5395 (first run) uses the `empty_state` action slot from step 1. B-5398
(role gating) uses `disabled_reason` on `<.button>`.

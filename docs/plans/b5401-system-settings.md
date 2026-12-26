# B-5401: slim System settings

## Problem
`/settings` ("System settings") has six tabs. GENERAL, the landing tab, shows
two hard-coded values ("Refresh Interval 5 seconds", "Theme Cyberdeck").
ANSIBLE is one read-only path. NOTIFICATIONS is a read-only webhook status
whose name collides with the personal `/notifications` page. API KEY STATUS
overlaps Account > API keys and carries an "MCP Server" card ("Tools: 62
read-only") that is information, not a setting. The add-on form sits in a
card header. The tab list order differs from the render order, and two
hand-rolled "DOSSIER" cards copy `dossier_card`.

## Scope
One file, `lib/ops_center_web/live/settings_live.ex`, and its tests. No
schema change, no migration, no new route.

1. **Three tabs**, in the order they render, landing on the first:
   - **Integrations**: GitHub (connection, GitHub App), Webhooks (the fleet
     default Discord or Slack webhook; was "Notifications"), Add-ons (list
     and register form).
   - **Access**: every API key on this installation, with revoke, and a link
     to the user's own keys on Account (`/security?tab=api_keys`).
   - **About**: the running version (release, commit, build hash) and the
     MCP endpoint with how to authenticate.
2. **The tab is part of the address** (`/settings?tab=access`), as on
   Account (B-5393): a reload or a link lands on the same tab. An unknown
   tab is Integrations. The old tab names map to the new ones (`github`,
   `notifications`, `addons` to Integrations; `api_keys` to Access;
   `general`, `ansible` to About), so an old link still opens the right
   place.
3. **Removed**: the Display card (both values were constants), the Ansible
   "Infra Path" (also a constant: nothing sets that config key and the
   Ansible runner is deprecated), the "Tools: N read-only" count and the MCP
   "Protocol" row. The MCP endpoint and how to authenticate move to About.
4. **Add-on form** leaves the card header: its own form (`#addon-form`)
   under the list, with a heading and one line of help.
5. **No hand-rolled cards**: the GitHub "Actions" card becomes buttons under
   the GitHub card (as the GitHub App section already does); "How it works"
   becomes plain text.
6. **Wording** (docs/glossary.md says the content of this page is this
   ticket's): sentence case, "mission" for project, no uppercase badges or
   buttons in the source, no "//".

## Not in scope
- Editing or re-tokening an add-on (B-5148).
- The "INSUFFICIENT CLEARANCE // …" flash for non-admins: the same string is
  in four LiveViews and `auth_helpers.ex`; it belongs to the role-aware UI
  work (B-5398).
- `ops_center_ui` 1.2.0 components (B-5403): `origin/main` pins v1.1.0 when
  this branch starts, so the page keeps to `dossier_card`, `tab_nav` and
  `empty_state` as they are there.

## Step-up (B-5106 / B-5393)
The guarded events keep their names (`revoke_fleet_key`, `disconnect_github`,
`save_addon`, `toggle_addon`, `delete_addon`), so `OpsCenterWeb.StepUp` needs
no change. `test/ops_center_web/step_up_test.exs` stays green; its acceptance
test loses one line (the switch to the old `addons` tab), because the add-on
form is now on the landing tab.

## Order
1. This plan, pushed.
2. Failing tests: the three tabs and the landing tab, the tab in the address,
   old names, nothing left of the Display card or the tool count, the add-on
   form outside a card header, the link to personal keys, About content; the
   existing settings tests moved to the new tabs and wording.
3. Implementation.
4. Gate, push, attest.

## Tests
- `test/ops_center_web/settings_live_test.exs` (tabs, Access, About).
- `test/ops_center_web/live/addons_settings_test.exs`,
  `github_settings_test.exs`, `notifications_settings_test.exs` (same
  behaviour on the Integrations tab).
- `test/ops_center_web/step_up_test.exs` green.

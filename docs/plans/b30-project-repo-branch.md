# B-30: an admin changes a project's repo and branch in the browser

A project's repo is shown on its page but can only be changed from a
console on the control plane. A wrong address, a renamed repo or a move to
another organisation blocks builds until someone with that access is around.

## Change

1. **Policy.** `:repo` and `:branch` join `Project`'s operator-only fields:
   only a platform admin may change them. Today a project owner or admin
   member could, through the general update action. Platform projects stay
   locked by `ProtectSystemProject`. Agents keep no path: `update_project`
   stays forbidden and no MCP tool is added.
2. **Address check** (`OpsCenter.Projects.RepoAddress`): accepts
   `owner/repo`, `git@host:owner/repo(.git)` and `https://host/owner/repo(.git)`.
   It refuses anything with a login or token (`https://user:tok@…`,
   `https://tok@…`), whitespace, a query or fragment, or `..`. The refusal
   message never echoes the input. Branch: a plain git ref name.
3. **Project page, "Source" panel** (platform admins only): repo and branch
   fields. "Review" shows the old and new address and says that saving does
   not deploy, and that the next push or build comes from there. "Confirm"
   saves it; it is a step-up event (fresh TOTP, B-5106).
4. **After saving** the flash says what is left: the new repo needs its
   deploy key and webhook (GitHub setup, B-24), and the old repo's should be
   removed.
5. **Record.** A repo or branch change records a change event (field names
   and actor) through `EmitChange`, so it shows on the project's timeline.

## Tests first

- RepoAddress: accepted forms; refused token/login/whitespace/query forms,
  with a message that doesn't contain the input; branch names.
- Policy: a project owner who isn't a platform admin can't change repo or
  branch; an admin can; a system project can't change.
- EmitChange records `repo`/`branch` as subjects.
- MissionLive: a non-admin has no Source panel and the event is refused;
  confirm without a fresh TOTP is redirected to step-up; with one it saves;
  a token address is refused without being shown back.
- `update_project` stays a forbidden agent tool.

Out of scope: the same form doesn't request a certificate for a new domain
(the ticket's related gap). Filed separately if not trivial.

## Decisions during the build

- The Source panel is its own card on the Settings tab, not two more fields
  in "edit config": that form saves without a step-up, and project owners
  use it. Only `confirm_repo` is a step-up event, so the review stays free.
- A refused address clears the review and shows only the reason; the form
  is re-rendered with the project's current values, never the input.
- `system` projects: the panel is hidden, and `ProtectSystemProject` still
  refuses the write underneath.
- The domain-certificate gap on the edit-config form stays out of scope.

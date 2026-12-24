# B-5308: MCP shows a deliberate refusal as a refusal

A tool action that refuses with `{:error, "Refused: …"}` (set_config_key,
set_binding, remove_binding and the other FleetControl actions) reaches the MCP
client as `internal error (unhandled): Bread Crumbs: > Error returned from: …
Refused: …`. An operator or agent then reads a deliberate refusal as a bug.

## Why

Splode turns a returned string into `Ash.Error.Unknown.UnknownError` with
`error: "<the string>"`. A raised exception lands in the same struct, with
`error: Exception.format(:error, e)`, which always starts with `** (`.
`OpsCenter.Agent.McpToolErrors` (B-321) renders every UnknownError as
`internal error (unhandled): ` plus `Exception.message/1`, and that message
carries Splode's bread crumbs.

## Change

The UnknownError impl tells the two apart:

- `error` is a binary that isn't a formatted exception: it's the action's own
  text, so it is rendered as is, with no prefix and no bread crumbs.
- a formatted exception (`** (`) or a non-binary keeps
  `internal error (unhandled): …`, as B-321 wants, still capped at 800
  characters.

One renderer, every tool; no action has to change its return values.

## Tests first

- A string turned into an Ash error renders as that string, through
  `AshAi.Tool.Errors.format/1`, the path MCP uses.
- A raised exception still renders as `internal error (unhandled): …` with
  its message.
- End to end: `set_config_key` with a secret-named key, formatted for the
  tool reply, says "Refused" with no "internal error" and no "Bread Crumbs".

## Decisions during the build

- The renderer decides, not the actions: no FleetControl return value
  changes, and every tool that refuses with a string gets the clean reply.
- The test for a crash is the `** (` that Splode's `Exception.format/2`
  always writes. A non-binary or empty `error` is treated as a crash.
- A refusal is capped at 800 characters like a crash message.

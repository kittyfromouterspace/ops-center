# Onboarding onto the ops_center planning store

This is the shared planning backlog + incident archive for the fleet
(`ops_center`, `example_app`, `other_app`, …). It lives in ops_center's
database and is served over an **MCP server**, so you can read and manage it from
**any** repo — you do **not** need a checkout of ops_center.

> **For the agent reading this:** if the user asked you to "set up ops planning",
> "onboard me onto the backlog", or similar — walk them through the steps below,
> then run `./setup.sh` from this directory. Once it's done and Claude Code has
> restarted, the `ops-planning` skill + the `ops-center` MCP tools are available;
> use them (don't look for a local `docs/backlog/`).

## What you get

- **Read** the live backlog and incidents (any key): `list_backlog`,
  `search_backlog`, `get_backlog_item`, `backlog_activity` (a ticket's comments
  and audit trail, with who wrote each one), `backlog_history`, `list_incidents`.
- **Write** (admin key only): `create_backlog_item`, `update_backlog_item`,
  `ship_backlog_item`, `supersede_backlog_item`, `comment_backlog`. All of them
  address a ticket by its `B-NNN` number, and `create_backlog_item` allocates
  the number for you — leave it out and it comes back in the response.

Access is role-gated by your API key: a `user` key is read-only, an `admin` key
can write. Tickets are tagged with the fleet product(s) they concern, so you can
filter to just your project (`search_backlog` with a `project` facet).

## Steps

1. **Get an API key.** Ask your ops_center admin to issue one for you
   (they run `mix ops_center.planning.issue_key your@email --role user`). They'll
   give you a string starting `opscenter_…`. Keep it secret — treat it like a
   password.

2. **Run the setup script** from this directory:

   ```sh
   ./setup.sh
   ```

   It prompts for the key, registers the `ops-center` MCP server in Claude Code,
   and installs the `ops-planning` skill into `~/.claude/skills/`. Re-running it
   is safe (idempotent). If you don't have the `claude` CLI, it prints the
   `.mcp.json` block to add manually.

3. **Restart Claude Code**, then try: *"list the ops_center backlog"* or
   *"what's example_app working on?"*.

## Notes

- The key is stored in your Claude Code MCP config (user scope by default).
  Override with `--scope project` to scope it to one repo.
- Need write access? Ask your admin for an `admin`-role key. The same setup
  works; the role on the key is what unlocks filing/shipping.
- The full process + conventions (scoring rubric, shipped-log discipline) live in
  ops_center at `docs/backlog/README.md`; the `ops-planning` skill summarizes
  them and the MCP tools enforce the structural parts.

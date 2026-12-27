# B-78: comment on the ticket page, ask a named person, "Waiting for you"

## Problem
A decision that needs another operator's answer has no place in OpsCenter.
Tickets carry comments, but the ticket page has no field to write one (only
the `comment_backlog` MCP tool can), a comment cannot be addressed to a
person, and nobody sees that an answer is expected.

## Change
1. **`BacklogItem :comment_from_page`** (new update action, admin only through
   the resource's write policy, **not** an MCP tool):
   - `summary`, required, at most 10,000 characters, refused when it looks
     like a secret (`NoSecrets`, extended to check arguments);
   - `ask_user_id`, optional. The person must be an active admin, not the
     author and not an agent identity: only admins can write the reply;
   - writes one `:commented` activity with `metadata`
     `{"via": "page", "asked_user_id": id}` (the second key only when someone
     is asked). No migration: `metadata` is an existing column;
   - unlike the other lifecycle actions, it **fails** when the activity row
     cannot be written. For them the row is a side effect; here it is the
     whole point, and a lost comment must not look saved.
2. **`BacklogActivity :waiting_for_me`** (read, actor-scoped): comments that
   ask the actor and have no later comment by the actor, from the page, on
   the same ticket. Oldest first. One reply answers every open question to
   that person on that ticket.
3. **Ticket page**: a comment form for admins with an "Ask" select, a note on
   who can read it, and "asked <email>" in the activity list.
4. **Backlog page**: a "Waiting for you" list above the queue, only when
   something is waiting. Each entry links to the ticket.
5. **Mission Control**: "Questions for you" in Needs you, linking to that list.
   The API's `needs_you` gets `questions` (ticket number, title, time; no
   message text), additive.

## Why a comment over MCP does not answer
An agent works with its owner's API key, so its comments carry the owner's
name. If they counted, an agent's progress note would silently remove a
question its owner never saw. `via` is written only by the page action and no
tool accepts metadata, so an agent cannot set it.

## Privacy
Comments are readable by everyone with ticket access, agents included, are
kept with the ticket and are copied to the connected ticketing provider. The
form says so. The API and Mission Control carry no message text.

## Not in scope
- a separate chat, an email to the person asked, a label for person or agent;
- asking from MCP;
- the secret check on `comment_backlog` (it has none today).

## Tests (written first)
- a page comment is saved with its author; asking puts it on the asked
  person's list and on nobody else's;
- the asked person's page comment clears it; their MCP comment (`:comment`),
  another person's comment, and their earlier comment do not;
- a new question after a reply waits again;
- asking a non-admin, a deactivated admin, an agent identity, oneself or an
  unknown id is refused, and nothing is saved;
- blank, too-long and secret-looking text is refused; a non-admin is forbidden;
- a failed activity write fails the action;
- `comment_from_page` is not an MCP tool;
- pages: the form for admins only, the list, the Mission Control count, the
  text kept after a refusal and the field emptied after a save.

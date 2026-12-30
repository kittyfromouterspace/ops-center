# B-83: Jira copies of comments say who wrote them and who is asked

## Problem
A comment copied to Jira starts with "B-NNN via OpsCenter:" and the text. Jira
shows the account whose token connects OpsCenter as the author, so a question
from one operator reads as if another operator wrote it. Nothing in the copy
says who is asked (B-78).

## Change
`TicketSyncWorker` passes the writer's and the asked person's e-mail address
along with the text. `Ticketing.Sync.perform_comment/2` puts one line above
the text, for Jira only:

- a question: `alice@example.com asks bob@example.com:`
- any other comment, ship note, etc.: `From alice@example.com:`
- no known writer (system rows, deleted account): no line, as before.

If the asked account no longer exists the line falls back to "From". Users
have no name field, so it is the address the ticket page already shows.

The line says "From", not "wrote": an agent comments with its owner's key and
carries the owner's address, exactly as on the ticket page.

## Privacy
The address reaches everyone who can read the Jira project. **GitHub copies
keep no names:** a GitHub issue can be public. The rule lives in `Sync` (policy),
not in the providers, and a provider added later gets no names by default.

## Not included
- Copies already in Jira stay as they are.
- No Jira mention or notification.
- No migration, no setting.

## Tests
`test/ops_center/ticketing/ticketing_test.exs`: question, plain comment, no
writer, deleted asked account, and a GitHub copy without any address.

# B-48: the footer strip survives a description edited in the Jira UI

Follow-up to B-32 (inbound never pushes back; inbound bodies lose the
`OpsCenter B-NN` footer). Raised in the review of #113.

## Why

Outbound, the Jira provider sends the footer as one paragraph whose text node
holds `---\nOpsCenter B-NN`. Inbound, `Footer.strip/1` removes it with a strict
pattern: exactly three dashes, optional spaces or tabs, one newline, the footer
line, end of body.

After someone edits a description in the Jira editor, the stored ADF need not
look like what we sent:

- the newline inside the text node can come back as a `hardBreak` node, which
  `adf_to_text/1` turns into `""`, giving `---OpsCenter B-NN`;
- the paragraph can be split in two, so the rule and the footer line are
  separated by a blank line;
- a `---` the editor reads as a divider becomes a `rule` node, which also turns
  into `""`;
- a non-breaking space can sit after the dashes.

Any of these makes the strip miss. The footer then stays in the Ops Center body,
and the next genuine outbound push adds a second one. No loop (B-32 holds), but
one extra footer per edit, visible in Jira.

## What

1. `Jira.adf_to_text/1`: `hardBreak` → `"\n"`, `rule` → `"---"`.
2. `Footer`: match three or more dashes, any horizontal whitespace (NBSP
   included) around them, and one or more line breaks (blank lines included)
   before the footer line. The footer must still be at the very end, and a body
   that only mentions `OpsCenter B-12` keeps it.
3. Tests first, in `test/ops_center/ticketing/ticketing_test.exs`:
   - ADF with `text("---") + hardBreak + text("OpsCenter B-NN")` round-trips to
     the plain body;
   - ADF with a `rule` node and the footer line in a separate paragraph;
   - plain-text variants: a longer rule, NBSP after the dashes, blank lines
     between rule and footer line, CRLF;
   - the existing "merely mentions OpsCenter" test still passes.

## Not here

- Markdown → ADF headings and code blocks (descriptions still show literal
  Markdown in Jira).
- The GitHub provider: GitHub returns the body we sent byte for byte; only the
  shared `Footer` pattern change applies to it.

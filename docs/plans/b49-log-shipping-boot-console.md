# B-49: LogShippingSilent ignores a VM's boot console

`LogShippingSilent` (B-1740) fires for a live app that shipped at least 100
lines in 24 h and none in the last 30 min. A quiet app can cross the
100-line floor on boot output alone: while a VM starts, the host agent
captures about 100 lines of kernel and startup console and ships them under
the project's `service`, with `node` set to the host agent's own node name
(`fusebox@<address>`). One deploy is enough, and 30 min later the alert
fires although the app never shipped anything itself and nothing broke.

## Change

- `counts/2` groups by `(service, hostname, node)`.
- `silent_sources/4` counts toward an app only rows whose `node` is not the
  host agent's (`fusebox@…`). Both windows use the same rule, so "was
  shipping" and "is shipping now" both mean lines the app shipped itself.
- Host syslog (`hostname`) counting is unchanged.

## Tests first (pure `silent_sources/4`)

- A live service whose 24 h lines are all boot console (node `fusebox@…`)
  and that has nothing in 30 min: no finding.
- The same service with enough lines of its own and none recently still
  fires, and its reported count excludes the console lines.
- Boot console in the last 30 min doesn't hide an app that stopped shipping
  its own lines.
- Rows without `node` keep counting (unchanged behaviour).

## Decisions during the build

- The host agent's rows are recognised by the node prefix `fusebox@`, the
  name its Erlang node always has (the cluster strategy uses the same).
- Counting the app's syslog `app_name` lines toward the project is left
  out: app_name doesn't map reliably to a project slug, and the rule's
  "was shipping" baseline must stay the app's own shipper.

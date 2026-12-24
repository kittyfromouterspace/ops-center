# B-33: the edge logs paths, never query strings

## Why

The public edge (`ft_https`, `ft_http` in `haproxy-base.cfg.j2`) logs with
`option httplog`, whose last field is the raw request line (`%{+Q}r`), query
string included. Those lines go to VictoriaLogs, where anyone with log access
(MCP `get_logs`, a VictoriaLogs query) can read them. A credential in a URL is
then stored: on 2026-12-23 a probe `POST
/api/webhooks/ticketing/jira?token=…` showed up verbatim within seconds. Jira's
system webhooks can only authenticate with `?token=`, and password-reset and
OAuth callback links carry secrets the same way.

The Referer capture leaks the same thing one hop later: a page whose URL holds
a token sends it as the Referer of the next request.

## What

1. `ft_https` and `ft_http` get an explicit `log-format`: HAProxy's own httplog
   format, character for character, with the request field `%{+Q}r` replaced by
   `"%HM %HP %HV"` (method, URI without query string, version). Everything
   before it is unchanged, so `OpsCenter.Traffic.LogLine`, EdgeSignals and the
   30 days of older lines keep parsing; `query` is simply `nil` from now on.
   `defaults` keeps `option httplog`: the tcp-mode fragments the edge appends
   (mailpit, mariadb, redis) inherit it and fall back to tcplog as today.
2. The Referer capture keeps only the part before `?`
   (`req.hdr(Referer),field(1,?)`).
3. Nothing reads the query: the classifier only used it to spot the external
   probe's `?__originprobe=`, and that probe hits `/health`, which is already
   excluded by path.

Checked by hand against `haproxy:2.8` and `haproxy:3.2` (podman): the config
is valid, and real requests log `"GET /api/webhooks/ticketing/jira HTTP/1.1"`,
a Referer of `https://app.example.org/reset`, an unchanged port-80 line, and
`"<BADREQ> <BADREQ> <BADREQ>"` for garbage.

## Tests first

`test/ops_center/infrastructure/haproxy_access_log_test.exs`:

- both public frontends carry the log-format; it is the httplog format with
  only the request field changed, and nothing in it logs the raw request line
  or the query (`%r`, `%HU`, `%HQ`, `query`);
- `defaults` still has `option httplog`;
- the Referer capture is cut at `?`;
- `LogLine` parses lines exactly as HAProxy wrote them with the new format
  (taken from the container run), and the classifier still excludes the
  bad-request line.

## Rollout

The template is applied by the haproxy Ansible play, not by the release
rollout: after the release, an owner-approved HAProxy run per edge
(`--check --diff` first; config validated by the role before reload). Lines
written before the run keep their query strings until VictoriaLogs retention
drops them; purging those is a separate decision.

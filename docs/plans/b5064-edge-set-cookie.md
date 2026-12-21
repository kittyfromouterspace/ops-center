# B-5064: a mounted add-on cannot set core's session cookie

## Problem
B-5061 removes core's session cookie from requests to a mounted add-on, but the edge passes the add-on's responses through untouched. The mount shares core's origin, so a response with `Set-Cookie: _ops_center_key=...; Path=/` would replace the user's ops center session in the browser. That allows session fixation, or a forced sign-out, from any mounted add-on.

## Change
`haproxy-base.cfg.j2`: on a mount, the edge rejects with 502 any response that has a `Set-Cookie` line for `haproxy_core_session_cookie`. It checks every line (`res.fhdr`), and the cookie name match ignores case and leading space.
- It rejects rather than strips: HAProxy cannot delete one `Set-Cookie` line and keep the others, and a well-behaved add-on never sends this cookie. The deny fails closed and shows up in the logs.
- The add-on's own cookies (e.g. `_agents_key`, path-scoped) pass. Core's own responses are not affected.

## Tests
`test/ops_center/infrastructure/haproxy_mount_edge_test.exs`, on real HAProxy 2.8. Red before the change:
- an add-on response that sets core's cookie (alone, after its own, or written in another case) is refused;
- an add-on setting only its own cookie passes;
- core setting its own cookie passes.

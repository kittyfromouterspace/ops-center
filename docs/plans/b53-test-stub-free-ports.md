# B-53: Ansible test stubs bind a free port

`infrastructure/tests/release_ref.yml` and `victorialogs_delete.yml` start a
Python HTTP stub on fixed ports (18765, 18766). Two quality gates on one
machine collide there: the second stub can't bind and exits, or a test talks
to the other gate's stub. That failed two gates on 2026-12-24 whose code was
fine.

Each stub now binds port 0 and writes the port it got to a temp file. The
start task prints "PID PORT", and the plays read both back through
`stub_pid`/`stub_port` facts on localhost. A guard test
(`test/infrastructure/test_stub_ports_test.exs`) refuses a stub in
`infrastructure/tests` that binds a literal port.

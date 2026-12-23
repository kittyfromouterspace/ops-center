# B-29: NextjsShimTest waits for process exit with a deadline

## Why

`test/infrastructure/nextjs_shim_test.exs` ("migrate and daemon/stop behave as described") failed once in the v1.1.34 release gate. It passed 10/10 times in isolation. The reference shim's `stop` sends TERM and returns at once; the processes exit afterwards. The test sleeps a fixed 200 ms and then asserts both pids are dead, which races under full-suite load.

## Change

- **Red first:** the fake `server.js` and `dist/queue-worker.js` exit 500 ms after SIGTERM, like an app draining requests. That makes the current check fail every time instead of under load only.
- **Fix:** replace the fixed sleep with a poll (every 50 ms, up to 5 s) for each pid to be gone. The assertion stays strict at the deadline.
- **Scope:** the shim itself is unchanged. The host supervises `/run/app.pid` and kills after its own timeout.

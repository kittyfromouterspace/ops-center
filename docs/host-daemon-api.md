# Host Daemon API Design

## Summary

The host daemon (`fc-hostd`) is a lightweight HTTP API server that runs on the bare metal host, listening on the bridge gateway IP only (172.20.0.1:9090). It wraps `fusebox-ctl` and a few raw SSH/curl commands, providing OpsCenter (and any VM) a way to manage VMs without needing SSH access to the host. This replaces the current pattern in `FirecrackerManager` where OpsCenter SSHes to `172.20.0.1` and shells out to `fusebox-ctl`.

## Motivation from Current Code

Looking at `lib/ops_center/infrastructure/firecracker_manager.ex`, every operation goes through `ssh_cmd/2` which spawns an SSH subprocess to the host, then runs `fusebox-ctl <args>`. This is fragile (SSH key management, BatchMode, StrictHostKeyChecking=no everywhere, SIGPIPE bugs) and slow (SSH connection overhead per call). The daemon eliminates all of that.

## Implementation Technology: Python 3 + http.server

Ubuntu 24.04 ships Python 3.12 by default. No extra packages needed. The daemon will be a single Python file using only stdlib modules: `http.server`, `json`, `subprocess`, `os`, `re`, `pathlib`, `hmac`, `hashlib`. No pip dependencies.

Why not bash+socat: JSON generation/parsing in bash is error-prone, and request body parsing is painful. Python's stdlib handles all of this cleanly with zero dependencies.

## Endpoint Design

Based on every call site in `firecracker_manager.ex`, `ansible_runner.ex`, `vm_deployer.ex`, and `deploy-vm.yml`:

```
Base URL: http://172.20.0.1:9090/api/v1

Authentication: Authorization: Bearer <HOST_DAEMON_TOKEN>
Content-Type: application/json (all requests and responses)
```

**Response envelope** (every response):
```json
{
  "ok": true|false,
  "data": { ... },
  "error": null | "error message",
  "stdout": "raw stdout from command",
  "stderr": "raw stderr from command",
  "exit_code": 0
}
```

### 1. Health / Ping

```
GET /api/v1/ping
```
No auth required. Returns `{"ok": true, "version": "1.0.0"}`. Used by callers to verify the daemon is up.

```bash
curl http://172.20.0.1:9090/api/v1/ping
```

### 2. List VMs

```
GET /api/v1/vms
```
Maps to: `fusebox-ctl list` but returns structured JSON instead of the table format.

Response `data`: array of VM objects matching the `cmd_status` JSON format.

```bash
curl -H "Authorization: Bearer $TOKEN" http://172.20.0.1:9090/api/v1/vms
```

Implementation note: The daemon should iterate instance state files in `/var/lib/firecracker/instances/*/state` directly (like `cmd_list` does) and produce JSON, rather than parsing the table output. This avoids the table-format parsing that `stop_old_vms/2` in `ansible_runner.ex` currently does with string splitting.

### 3. VM Status

```
GET /api/v1/vms/:name
```
Maps to: `fusebox-ctl status <name>`

The `cmd_status` function already outputs JSON, so the daemon wraps it directly.

```bash
curl -H "Authorization: Bearer $TOKEN" http://172.20.0.1:9090/api/v1/vms/ops-center-v20260319120000
```

### 4. Start VM

```
POST /api/v1/vms
```
Maps to: `fusebox-ctl start <name> --image <path> [--memory <mb>] [--cpu <n>] [--ip <ip>] [--persistent]`

Request body:
```json
{
  "name": "ops-center-v20260319120000",
  "image": "/var/lib/firecracker/images/ops_center_20260319120000.ext4",
  "memory": 1024,
  "cpu": 2,
  "ip": "172.20.0.12",
  "persistent": false
}
```
Required: `name`, `image`. Optional: `memory` (default 512), `cpu` (default 1), `ip` (auto-allocated), `persistent` (default false).

Response `data`: `{"ip": "172.20.0.12"}` (the IP echoed by `cmd_start`).

This is a long-running call (~30s for SSH boot wait). The HTTP timeout should be generous (120s).

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"name":"ops-center-v20260319","image":"/var/lib/firecracker/images/ops_center_20260319.ext4","memory":1024,"cpu":2,"ip":"172.20.0.12"}' \
  http://172.20.0.1:9090/api/v1/vms
```

### 5. Stop VM

```
DELETE /api/v1/vms/:name
```
Maps to: `fusebox-ctl stop <name> [--force]`

Query parameter: `?force=true` for SIGKILL.

```bash
curl -X DELETE -H "Authorization: Bearer $TOKEN" \
  http://172.20.0.1:9090/api/v1/vms/ops-center-v20260319?force=true
```

### 6. VM IP

```
GET /api/v1/vms/:name/ip
```
Maps to: `fusebox-ctl ip <name>`

Response `data`: `{"ip": "172.20.0.12"}`

```bash
curl -H "Authorization: Bearer $TOKEN" http://172.20.0.1:9090/api/v1/vms/ops-center-v20260319/ip
```

### 7. VM Logs

```
GET /api/v1/vms/:name/logs?lines=100
```
Maps to: `fusebox-ctl logs <name> --lines <n>`

Response `data`: `{"stdout_log": "...", "firecracker_log": "..."}`

```bash
curl -H "Authorization: Bearer $TOKEN" \
  "http://172.20.0.1:9090/api/v1/vms/ops-center-current/logs?lines=50"
```

### 8. Push Environment

```
POST /api/v1/vms/:name/push-env
```
Maps to: `fusebox-ctl push-env <name> <env-file>`

Uses a path-based approach -- references an existing env file on the host rather than transmitting secrets over HTTP. Since the network is the bridge (local only, not routed), both inline and path-based are acceptable, but the path-based approach is simpler and matches the current Ansible/Elixir usage pattern.

Request body:
```json
{"env_file": "/etc/firecracker/ops_center.env"}
```

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"env_file":"/etc/firecracker/ops_center.env"}' \
  http://172.20.0.1:9090/api/v1/vms/ops-center-current/push-env
```

### 9. Image Inject

```
POST /api/v1/images/inject
```
Maps to: `fusebox-ctl image-inject <base-image> <tarball> <output-image> [--size <mb>] [--env-file <path>]`

Request body:
```json
{
  "base_image": "/var/lib/firecracker/images/blog_app-prebaked.ext4",
  "fallback_base_image": "/var/lib/firecracker/images/runtime-base.ext4",
  "tarball": "/var/lib/firecracker/releases/ops_center/ops_center_20260319.tar.gz",
  "output_image": "/var/lib/firecracker/images/ops_center_20260319.ext4",
  "env_file": "/etc/firecracker/ops_center.env",
  "size_mb": null
}
```
Required: `base_image`, `tarball`, `output_image`. Optional: `size_mb`, `env_file`, `fallback_base_image`, `packages_file`.

- `env_file`: Bakes the env file into the image at `/etc/app.env` (sourced by init at boot).
- `fallback_base_image`: Used if `base_image` doesn't exist on disk (e.g., prebaked image not yet built).
- `packages_file`: Only used at deploy time if prebaked base wasn't available (skipped when using prebaked base).

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"base_image":"/var/lib/firecracker/images/runtime-base.ext4","tarball":"/var/lib/firecracker/releases/ops_center/ops_center_20260319.tar.gz","output_image":"/var/lib/firecracker/images/ops_center_20260319.ext4"}' \
  http://172.20.0.1:9090/api/v1/images/inject
```

### 10. SSH Exec

```
POST /api/v1/vms/:name/exec
```
Maps to: `fusebox-ctl ssh <name> <command>`

Request body:
```json
{
  "command": "set -a; . /etc/app.env; set +a; /opt/app/bin/ops_center eval 'OpsCenter.Release.migrate()'"
}
```

Response includes full stdout/stderr. Timeout: 120s (matching `@ssh_timeout` in `firecracker_manager.ex`).

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"command":"cat /etc/app.env"}' \
  http://172.20.0.1:9090/api/v1/vms/ops-center-current/exec
```

### 11. Health Check (curl inside VM)

```
GET /api/v1/vms/:name/health?path=/health&port=4000
```
Maps to: the `health_check/4` function in `FirecrackerManager` which does `curl -sf http://<vm_ip>:<port><path>` via SSH to the host. With the daemon running on the host, this becomes a direct curl from the host.

Response `data`: `{"healthy": true, "response": "OK"}` or `{"healthy": false, "error": "connection refused"}`

```bash
curl -H "Authorization: Bearer $TOKEN" \
  "http://172.20.0.1:9090/api/v1/vms/ops-center-current/health?path=/health&port=4000"
```

### 12. Cleanup

```
POST /api/v1/cleanup
```
Maps to: `fusebox-ctl cleanup [--keep <n>]`

Request body:
```json
{"keep": 5}
```

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"keep":5}' \
  http://172.20.0.1:9090/api/v1/cleanup
```

### 13. Host Exec (raw command on host)

```
POST /api/v1/host/exec
```
This covers the remaining cases where `FirecrackerManager.ssh_exec/3` is called with `"unused"` as the VM name -- it's really just running a command on the host (like `ln -sfn` for symlinks, `scp` for copying releases, `test -f` for checking files).

Request body:
```json
{
  "command": "ls -l /var/lib/firecracker/artifacts/ops_center/"
}
```

This endpoint requires the strictest input validation (see Security section).
Note: mutable symlinks like `-current.ext4` are banned (manifest §1.3); content-addressed paths are the only legitimate references.

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"command":"ls /var/lib/firecracker/images/"}' \
  http://172.20.0.1:9090/api/v1/host/exec
```

### 14. Image Prebake

```
POST /api/v1/images/prebake
```
Maps to: `fusebox-ctl image-prebake <base-image> <output-image> --packages <file> [--size <mb>]`

Pre-bakes a VM image with packages installed. Used by the daily `prebake-images` timer.

Request body:
```json
{
  "base_image": "/var/lib/firecracker/images/runtime-base.ext4",
  "output_image": "/var/lib/firecracker/images/blog_app-prebaked.ext4",
  "packages_file": "/var/lib/firecracker/releases/blog_app/blog_app_20260327.packages",
  "size_mb": null
}
```
Required: `base_image`, `output_image`, `packages_file`. Optional: `size_mb`. Timeout: 600s.

### 15. VM Ready Signal

```
POST /api/v1/vms/:name/ready
```
**Unauthenticated** — called by the VM init script after sshd starts. Writes to the readiness FIFO at `/var/lib/firecracker/instances/:name/ready.pipe` to unblock `fusebox-ctl start`. Returns 404 if no FIFO exists (no pending wait).

### 16. App Ready Signal

```
POST /api/v1/vms/:name/app-ready
```
**Unauthenticated** — called by the VM init script after the app health check passes. Writes to `/var/lib/firecracker/instances/:name/app-ready.pipe`.

### 17. Wait for App Ready

```
GET /api/v1/vms/:name/wait-ready?timeout=60
```
Blocks until the app-ready FIFO is signaled or timeout expires. Used by the deploy pipeline instead of polling the health endpoint.

Response: `{"ok": true, "data": {"ready": true}}` or `{"ok": true, "data": {"ready": false, "timeout": true}}`.

## Error Handling

**HTTP Status Codes:**
- `200` -- success
- `400` -- bad request (missing required fields, invalid input)
- `401` -- missing or invalid bearer token
- `404` -- VM not found (for `/vms/:name` endpoints)
- `409` -- conflict (e.g., VM already running on `start`)
- `422` -- validation failed (path traversal detected, file not found)
- `500` -- internal error (command failed, unexpected exception)
- `504` -- command timeout

**Error response format:**
```json
{
  "ok": false,
  "data": null,
  "error": "VM 'foo' is already running (PID 12345)",
  "stdout": "...",
  "stderr": "ERROR: VM 'foo' is already running (PID 12345)",
  "exit_code": 1
}
```

The daemon parses `fusebox-ctl` exit codes and stderr to select the appropriate HTTP status:
- Exit 0 = 200
- stderr contains "not found" = 404
- stderr contains "already running" = 409
- stderr contains "not found:" (file) = 422
- Exit non-zero otherwise = 500
- Subprocess timeout = 504

## Security

**1. Bind address:** Listen ONLY on `172.20.0.1:9090`. Not `0.0.0.0`. This restricts access to VMs on the bridge network. No internet-facing exposure.

**2. Bearer token auth:** Every request (except `/api/v1/ping`) must include `Authorization: Bearer <token>`. The token is read from `HOST_DAEMON_TOKEN` env var at startup. Use constant-time comparison (`hmac.compare_digest`).

**3. VM name validation:** Restrict to `^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$`. Reject anything else with 400.

**4. Path validation for file arguments** (`image`, `base_image`, `tarball`, `output_image`, `env_file`):
- Resolve with `os.path.realpath()` to eliminate `..`, symlinks, etc.
- Allowlist of permitted prefixes:
  - `/var/lib/firecracker/images/`
  - `/var/lib/firecracker/releases/`
  - `/var/lib/firecracker/instances/`
  - `/etc/firecracker/`
- Reject any path outside these directories with 422.

**5. Host exec command restriction:** The `/api/v1/host/exec` endpoint is the most dangerous. Two options:

Option A (recommended): Allowlist specific command patterns instead of allowing arbitrary commands. The current codebase only uses host exec for:
- `ln -sfn <path> <path>` (symlink updates)
- `test -f <path>` (file existence checks)
- `scp` (release copies between servers)
- `mkdir -p <path>`

Implement a command parser that matches against these patterns and validates all path arguments.

Option B: Allow arbitrary commands but log everything and apply a command blocklist (`rm -rf /`, `dd`, `mkfs`, etc.). This is weaker.

**6. Request size limits:** Cap request body at 1MB (env files are small, commands are short). The daemon reads `Content-Length` and rejects oversized bodies.

**7. Timeout enforcement:** All subprocess calls use `subprocess.run(timeout=120)`. The `start` endpoint uses `timeout=180` (boot wait is up to 30s).

**8. Logging:** Log every request (method, path, source IP, response status) to syslog/journald. Log full command lines for exec endpoints.

**9. No TLS needed:** The bridge network is host-local. Traffic never leaves the machine. TLS would add complexity with no security benefit.

## Implementation Approach

**Single file:** `/usr/local/bin/fc-hostd` (or `/opt/fc-hostd/fc-hostd.py`)

**Structure:**
```
fc-hostd.py (~400 lines)
  - RequestHandler(BaseHTTPRequestHandler)
    - route dispatch based on path regex matching
    - auth check decorator
    - JSON parsing helpers
  - Validator class (name validation, path validation)
  - run_ctl(args, timeout) -> (exit_code, stdout, stderr)
  - run_cmd(cmd, timeout) -> (exit_code, stdout, stderr)
  - main() -> bind and serve
```

**Systemd unit:** `fc-hostd.service`
```ini
[Unit]
Description=Firecracker Host Daemon
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/fc-hostd
EnvironmentFile=/etc/fc-hostd/env
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

**Env file:** `/etc/fc-hostd/env`
```
HOST_DAEMON_TOKEN=<random-64-char-hex>
```

**Concurrency:** Python's `http.server` is single-threaded by default. Use `ThreadingHTTPServer` (stdlib, Python 3.7+) for concurrent requests. This is important because `start` takes ~30s and should not block `list` or `status` calls. Each request handler thread spawns subprocesses independently.

**Deployment via Ansible:** Add a new role `host_daemon` that:
1. Copies `fc-hostd.py` to `/usr/local/bin/fc-hostd`
2. Creates `/etc/fc-hostd/env` with a vault-stored token
3. Installs and enables `fc-hostd.service`
4. Adds the token to OpsCenter's env file as `HOST_DAEMON_TOKEN`

## Migration Path

The Elixir side (`FirecrackerManager`) gets a new implementation that uses `Req` HTTP calls instead of SSH. The interface stays identical -- `start_vm/3`, `stop_vm/3`, etc. The SSH-based implementation can remain as a fallback or be removed once the daemon is proven stable.

The `ssh_streaming/3` function (used for build scripts) is the one case that does NOT map to the daemon -- build commands run in the build VM via SSH and stream output. That can stay as SSH, or become a separate streaming endpoint later (SSE/chunked transfer).

## Files That Need Changes

On the Elixir side, `FirecrackerManager` would get a new HTTP-based backend. On the infrastructure side, a new Ansible role deploys the daemon. The `fusebox-ctl` script itself stays unchanged -- the daemon wraps it.

## Critical Files for Implementation

- `infrastructure/roles/firecracker/files/fusebox-ctl` - The CLI tool being wrapped; defines all commands, arguments, exit codes, and output formats the daemon must handle
- `lib/ops_center/infrastructure/firecracker_manager.ex` - The Elixir client that will switch from SSH to HTTP calls; defines the exact interface contract
- `lib/ops_center/infrastructure/vm_deployer.ex` - Primary consumer of FirecrackerManager; its call patterns (especially the "unused" VM name hack for host exec) dictate which endpoints are needed
- `lib/ops_center/infrastructure/ansible_runner.ex` - Self-deploy logic with blue-green swap; exercises the most complex multi-step workflow through the API
- `infrastructure/playbooks/deploy-vm.yml` - Reference for the complete deploy sequence; validates that the API covers all operations needed for a full deployment

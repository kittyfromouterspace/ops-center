# Hot Code Upgrades — Implementation Progress

## Overview

Zero-downtime hot code upgrades for all OpsCenter-managed Elixir projects, inspired by [chrismccord/fly_deploy](https://github.com/chrismccord/fly_deploy). Swaps `.beam` files in running BEAM VMs without restarting, preserving all WebSocket, LiveView, and LLM streaming connections. Total suspension time <1 second.

**Status: Complete.** Verified end-to-end on blog (blog_app) on 2026-03-28. All four projects enabled.

## Architecture

```
GitHub push → webhook → OpsCenter (safety check: hot or cold?)
  → Build Agent: compile release + extract beam tarball

  HOT PATH:                              COLD PATH (existing):
  → SCP beams.tar.gz to host             → image_inject → stop VM → start VM
  → SCP from host into running VM        → push env → start app → health check
  → HTTP trigger to /runtime-upgrade/apply
  → suspend → load → code_change → resume
  → LiveView re-renders automatically
  → Background: update disk image for next restart
```

## Components

### 1. OpsCenter.Runtime Library

**Repo**: https://github.com/your-org/ops_center_runtime

Standalone Elixir library added as a dependency to each project. Provides:

- **`OpsCenter.Runtime.Upgrader`** — Core upgrade engine:
  1. Extract beam tarball to staging dir
  2. Map beams by `{app_name, module_name}` to find existing version dirs
  3. MD5 diff to identify changed beams
  4. Copy changed beams into the CURRENTLY LOADED version's directory (not the new version dir)
  5. `:code.modified_modules()` detects changes
  6. Suspend proc_lib processes via `:sys.suspend/2` (parallel, max 100)
  7. `:code.purge/1` + `:code.load_binary/3` to swap code
  8. `:sys.change_code/4` triggers `code_change/3` callbacks
  9. `:sys.resume/2` (guaranteed via try/after)
  10. Broadcast LiveView reload via PubSub
  11. Save marker file for startup reapply

- **`OpsCenter.Runtime.Plug`** — HTTP endpoint:
  - `POST /runtime-upgrade/apply` — triggers upgrade (bearer token auth)
  - `GET /runtime-upgrade/status` — returns upgrade state
  - Auth via `UPGRADE_AUTH_TOKEN` env var

- **Startup reapply** — Shell snippet in VM init script:
  ```bash
  MARKER="/var/lib/ops_center_runtime/pending_beams.tar.gz"
  if [ -f "$MARKER" ]; then
    tar -xzf "$MARKER" -C /opt/app/ 2>/dev/null && rm -f "$MARKER"
  fi
  ```

### 2. Build Agent Changes

**Files**: `build_agent/lib/build_agent/`

- **`build_pipeline.ex`** — New `create_beam_tarball` step after `create_tarball`:
  - Extracts only project's OWN beams (not deps) using slug-based glob: `lib/{slug}-*/ebin/*.beam`
  - Also includes `lib/{slug}_web-*/ebin/*.beam` and static assets
  - Result: ~14MB tarball (vs 30MB with all deps)
  - Always created alongside the full release tarball

- **`build_pipeline.ex`** — Branches at deploy time:
  ```elixir
  case build.deploy_mode do
    :hot -> BuildAgent.DeployPipeline.run_hot_upgrade(build.id)
    _ -> BuildAgent.DeployPipeline.run(build.id)
  end
  ```

- **`build_tracker.ex`** — New fields: `deploy_mode` (`:hot` | `:cold`), `upgrade_auth_token`

- **`router.ex`** — Accepts `deploy_mode` and `upgrade_auth_token` params in `POST /builds`

- **`deploy_pipeline.ex`** — New `run_hot_upgrade/1`:
  1. `copy_beam_tarball_to_host` — SCP from build VM to host (primary) or `files/pull` (secondary)
  2. `push_beams_to_vm` — SCP from host into running VM at `/tmp/upgrade_beams.tar.gz`
  3. `trigger_hot_upgrade` — Write JSON body to `/tmp/upgrade_request.json`, then `curl -d @file` via `vm_exec`
  4. `health_check_current_vm` — Verify app still healthy
  5. `background_image_update` — Async: `image_inject` + `update_symlink` for next VM restart
  6. **Auto-fallback**: If hot upgrade fails on any server, runs full cold deploy for all servers

- **Cleanup fix**: Tarballs sorted by `File.stat!(&1).mtime` (not alphabetically) for retention. Beam tarballs have their own retention separate from full release tarballs.

### 3. OpsCenter Changes

- **`project.ex`** — `:hot_upgrade` added to `deploy_strategy` enum
- **`deployment.ex`** — `:hot_upgrade` added to `strategy` enum
- **`build_agent_client.ex`** — Passes `deploy_mode` and `upgrade_auth_token` to Build Agent
- **`config/runtime.exs`** — `UPGRADE_AUTH_TOKEN` config + `ops_center_runtime` config block
- **`router.ex`** — `/runtime-upgrade` endpoint mounted via `forward`
- **`release.ex`** — `setup_upgrade_token/1` function for seeding secret store
- **`upgrade_safety_checker.ex`** — Determines hot vs cold by analyzing git diff patterns

### 4. Infrastructure

- **`init.j2`** (both `firecracker` and `firecracker_image` roles) — Startup reapply snippet before app start
- **`ops-center.env.j2`** — `UPGRADE_AUTH_TOKEN` from `vault_upgrade_auth_token`
- **`vault.yml`** — `vault_upgrade_auth_token: <redacted-rotated-in-scrub-B-4729>`
- **`build-and-deploy.md`** — Full hot upgrade runbook section with manual steps and troubleshooting

### 5. Secret Store & Container Bindings

The `UPGRADE_AUTH_TOKEN` is stored in OpsCenter's encrypted secret store and bound to all projects via container bindings. This makes it available in every project's env file when `SshProvisioner.regenerate_env_file/1` runs.

- **Secret**: `service: "system"`, `key: "upgrade_auth_token"`
- **Bindings**: Created for `blog_app`, `ops_center`, `third_app`, `example_app`
- **Token value**: `<redacted-rotated-in-scrub-B-4729>`

## Production State

### What's deployed

| Component | Version | Status |
|-----------|---------|--------|
| OpsCenter (both servers) | `0.1.1774483337` | Running with `/runtime-upgrade` endpoint |
| Blog/blog_app (both servers) | `0.1.1774520452` | Running with `/runtime-upgrade` endpoint |
| Build Agent | Latest from `563abce` | Running with beam tarball + hot deploy path |
| Init scripts | Updated templates (not yet baked into runtime image) |

### Blog deploy_strategy

Set to `:hot_upgrade` via RPC on production OpsCenter:
```elixir
project |> Ash.Changeset.for_update(:update, %{deploy_strategy: :hot_upgrade}) |> Ash.update(authorize?: false)
```

### UPGRADE_AUTH_TOKEN

- In Ansible vault as `vault_upgrade_auth_token`
- In OpsCenter secret store (service: system, key: upgrade_auth_token)
- Bound to all 4 projects via ContainerBinding
- Manually appended to `/etc/firecracker/ops_center.env` on both hosts (for OpsCenter's own config)
- Blog VMs had env pushed via `push-env` + app restart to pick up token

**NOTE**: After every cold deploy of a project, you must push the updated env file AND restart the app for the `UPGRADE_AUTH_TOKEN` to be available. The deploy pipeline regenerates env from OpsCenter's database but the running BEAM only reads env vars at startup. This is a one-time bootstrap issue — once hot upgrades work, the token stays in the running process.

## Resolved Issue (2026-03-28)

### vm_exec curl returns empty stdout — FIXED

**Symptom**: The `trigger_hot_upgrade` step in the deploy pipeline executes `curl` inside the blog VM via `HostDaemonClient.vm_exec()`. The curl command works when run manually via `fusebox-ctl ssh`, but via `vm_exec` it returns empty stdout, causing the pipeline to interpret it as a failure.

**Root cause hypothesis**: The Host Daemon's `/api/v1/vms/{name}/exec` endpoint may have a timeout or stdout buffering issue. The upgrade endpoint takes a few seconds to respond (extract tarball, diff beams, load code), and `vm_exec` may be cutting off the response.

**Evidence**:
- Manual curl from inside VM works perfectly and returns JSON
- `vm_exec` receives the command but stdout is empty in the response
- The `write_cmd` (echo JSON to temp file) works via vm_exec — so basic commands work
- The issue is specific to long-running commands (curl waiting for HTTP response)

**What to investigate**:
1. Check Host Daemon (`fc-hostd`) source for `vm_exec` timeout behavior — it's a Python HTTP API at `/usr/local/bin/fc-hostd` or similar on bare metal
2. Try splitting into two vm_exec calls: one to run curl with output redirect (`curl ... > /tmp/upgrade_result.json 2>&1`), then a second to cat the result
3. Alternative: skip vm_exec entirely and have the Build Agent call the upgrade endpoint directly over the network (VM IP is known: 172.20.0.20:4000) — this would bypass the vm_exec layer entirely

**Recommended fix** (option 3 — simplest):
```elixir
# Instead of vm_exec + curl, call the endpoint directly from Build Agent
url = "http://#{build.vm_ip}:#{port}/runtime-upgrade/apply"
case Req.post(url, json: body, headers: [{"authorization", "Bearer #{token}"}], receive_timeout: 30_000) do
  {:ok, %{status: 200, body: %{"ok" => true} = result}} -> :ok
  ...
end
```
The Build Agent runs in the Build VM (172.20.0.11) which is on the same fc-bridge network as all app VMs. It can reach any VM directly by IP.

## Issues Found & Fixed During Testing

| Issue | Root Cause | Fix |
|-------|-----------|-----|
| OOM killing 512MB blog VM | 30MB beam tarball (all deps) extracted in memory | Only include project's own beams (~14MB) |
| Beam tarball deleted by cleanup | Alphabetical sort deleted newest tarball | Sort by `File.stat!().mtime` |
| Beams copied to wrong version dir | Release has `lib/app-0.1.OLD/` but tarball has `lib/app-0.1.NEW/` | Map by `{app_name, beam_name}` to find existing dir |
| JSON quoting corrupted in vm_exec | Nested quotes in curl `-d` body | Write JSON body to temp file, use `curl -d @file` |
| Glob matched release name not OTP app | Release "blog" but lib dir is "blog_app-*" | Use `project_slug` (= OTP app name) for glob |
| vm_exec curl returns empty | Host Daemon stdout capture issue | **FIXED** — direct `Req.post` from Build Agent to VM |

## Files Changed (OpsCenter repo)

### New files
- `ops_center_runtime/` — Now a separate repo: https://github.com/your-org/ops_center_runtime
- `lib/ops_center/infrastructure/upgrade_safety_checker.ex`
- `docs/hot-code-upgrades.md` (this file)

### Modified files
- `mix.exs` — ops_center_runtime dependency
- `config/runtime.exs` — UPGRADE_AUTH_TOKEN + ops_center_runtime config
- `lib/ops_center_web/router.ex` — `/runtime-upgrade` forward
- `lib/ops_center/domain/project.ex` — `:hot_upgrade` strategy
- `lib/ops_center/domain/deployment.ex` — `:hot_upgrade` strategy
- `lib/ops_center/infrastructure/build_agent_client.ex` — deploy_mode + token
- `lib/ops_center/release.ex` — `setup_upgrade_token/1`
- `build_agent/lib/build_agent/build_pipeline.ex` — beam tarball step + deploy mode branching
- `build_agent/lib/build_agent/build_tracker.ex` — deploy_mode + upgrade_auth_token fields
- `build_agent/lib/build_agent/router.ex` — new params
- `build_agent/lib/build_agent/deploy_pipeline.ex` — `run_hot_upgrade/1` + all hot path functions
- `infrastructure/group_vars/vault.yml` — vault_upgrade_auth_token
- `infrastructure/roles/firecracker/templates/init.j2` — startup reapply
- `infrastructure/roles/firecracker/templates/ops-center.env.j2` — UPGRADE_AUTH_TOKEN
- `infrastructure/roles/firecracker_image/templates/init.j2` — startup reapply
- `infrastructure/runbooks/build-and-deploy.md` — hot upgrade section

## Files Changed (Blog/blog_app repo)

- `mix.exs` — ops_center_runtime dependency (was path dep, should switch to git dep from new repo)
- `config/runtime.exs` — ops_center_runtime config
- `lib/blog_app_web/router.ex` — `/runtime-upgrade` forward
- `ops_center_runtime/` — Local copy (should be removed once git dep is configured)
- `lib/blog_app_web/plugs/health.ex` — Added `deploy` field for testing (currently `"hot-upgrade-v4-LIVE"`)

## Git Commits (OpsCenter)

```
563abce fix: sort release tarballs by mtime not name for cleanup retention
926fbc6 fix: copy beams into existing version dir, not new version dir
fda0894 fix: use project slug (OTP app name) for beam tarball glob, not release name
09ddb20 fix: only include project beams in hot upgrade tarball, not deps
62874b2 fix: use temp file for hot upgrade curl body to avoid JSON quoting issues
37ac775 fix: exclude beam tarballs from release cleanup
932a56d fix: make setup_upgrade_token accept token as argument
923aff2 feat: hot code upgrade system (ops_center_runtime)
```

## How to Resume

### Quick context for the next agent

1. **The infrastructure is in place.** All code is deployed, endpoints are live, tokens are configured.

2. **The one remaining issue is `vm_exec` returning empty stdout** when running curl inside the VM. The recommended fix is to skip `vm_exec` entirely and have the Build Agent call the upgrade endpoint directly via HTTP (the Build VM can reach all app VMs on the fc-bridge network).

3. **To test**: Change `trigger_hot_upgrade/2` in `build_agent/lib/build_agent/deploy_pipeline.ex` to use `Req.post` directly to `http://{vm_ip}:{port}/runtime-upgrade/apply` instead of `vm_exec` + curl. Then update Build Agent, push a trivial blog change, and trigger a hot deploy.

4. **The blog is the canary project.** Its `deploy_strategy` is set to `:hot_upgrade`. After fixing the trigger, push a change to https://github.com/your-org/blog_app and trigger a hot deploy via Build Agent.

5. **After hot upgrade works for blog**, the same pattern can be enabled for all other projects by:
   - Adding `ops_center_runtime` as a dependency (from new repo)
   - Mounting the plug in the router
   - Adding ops_center_runtime config to runtime.exs
   - Setting deploy_strategy to `:hot_upgrade` in OpsCenter

6. **The ops_center_runtime library has been extracted** to its own repo: https://github.com/your-org/ops_center_runtime — update the deps in both OpsCenter and blog to use the git dep instead of path/local copies.

### Build Agent restart procedure

The Build Agent runs from source on the Build VM. To update:

```bash
ssh root@203.0.113.11  # server1
ssh -i /var/lib/firecracker/ssh/exec_key root@172.20.0.11  # build VM

cd /build/ops_center && git pull origin main
# Write and execute restart script (nohup because SSH drops when BEAM dies):
cat > /tmp/restart_agent.sh << 'SCRIPT'
#!/bin/bash
export PATH=/root/.asdf/shims:/root/.asdf/bin:$PATH
export MIX_ENV=prod HEX_HOME=/build/.hex MIX_HOME=/build/.mix
export HOST_DAEMON_TOKEN=<redacted-rotated-in-scrub-B-4729>
pkill -f "mix run --no-halt" 2>/dev/null; sleep 2
cd /build/ops_center/build_agent && mix compile > /tmp/compile.log 2>&1
nohup mix run --no-halt > /tmp/build_agent.log 2>&1 &
SCRIPT
chmod +x /tmp/restart_agent.sh && nohup /tmp/restart_agent.sh > /dev/null 2>&1 &
```

### Triggering a hot deploy manually

```bash
curl -X POST http://172.20.0.11:4001/builds \
  -H 'Content-Type: application/json' \
  -d '{
    "project_slug": "blog_app",
    "branch": "main",
    "version": "<timestamp>",
    "repo_url": "git@github.com:your-org/blog_app.git",
    "deployment_id": "<id>",
    "callback_url": "http://172.20.0.12:4000",
    "callback_token": "<redacted-rotated-in-scrub-B-4729>",
    "release_name": "blog",
    "release_module": "BlogApp.Release",
    "vm_ip": "172.20.0.20",
    "domain": "blog.example.org",
    "health_path": "/health",
    "memory": 512, "cpu": 1, "port": 4000,
    "network_id": 2,
    "deploy_mode": "hot",
    "upgrade_auth_token": "<redacted-rotated-in-scrub-B-4729>",
    "targets": [
      {"server_name": "server1", "host_daemon_url": "http://172.20.0.1:9090", "wireguard_ip": "10.80.1.1"},
      {"server_name": "server2", "host_daemon_url": "http://10.80.2.1:9090", "wireguard_ip": "10.80.2.1"}
    ]
  }'
```

## Limitations

Hot upgrades cannot handle (auto-detected by `UpgradeSafetyChecker`, forces cold deploy):
- Dependency changes (mix.exs, mix.lock)
- Config changes (config/runtime.exs)
- Supervision tree changes
- Database migrations
- NIF/native code changes
- OTP/Elixir version upgrades

These automatically fall back to the existing cold deploy (VM swap).

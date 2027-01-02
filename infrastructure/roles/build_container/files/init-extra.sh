#!/bin/bash
# Build-agent-specific VM init hook.
#
# bash, not ash — we need process substitution for log tee'ing, and the
# `bash` package is in the rootfs (it's a build_container layer).
#
# Runs from /sbin/init AFTER the sidecar (/dev/vdb → /persistent) has
# been mounted and BEFORE the VM signals readiness.
#
# Responsibilities:
#   1. Bind-mount sidecar subdirs into the canonical paths the build
#      pipeline expects (/build, /root/.asdf, /root/.ssh, /etc/ssh).
#   2. Bootstrap the toolchain on first boot (asdf + Erlang + Elixir).
#   3. Clone or fetch project repos.
#   4. Build the build_agent release.
#   5. Start the build_agent daemon.
#
# Idempotent. Anything already done on the sidecar is left in place. A
# fresh sidecar takes ~10 min to fully bootstrap (Erlang compile). A
# pre-bootstrapped sidecar is ready in seconds.
#
# This is the ONLY path that writes to the sidecar. The host MUST NEVER
# loop-mount the sidecar file while the VM owns it — see manifest §2.2.

set -e

LOG=/var/log/init-extra.log
# Avoid /var/lock — Alpine's busybox /var/lock is a symlink to ../run/lock
# (a dangling target) which mkdir refuses to follow. /run is a tmpfs
# created at boot and always writable.
LOCK=/run/init-extra.lock
mkdir -p /var/log

# Serialize concurrent invocations: init.j2 calls us on every boot,
# Ansible also calls us explicitly after pushing deploy keys + env.
# Without a lock, both can race on the toolchain bootstrap and corrupt
# /root/.asdf or the build_agent build.
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "==> $(date -u) init-extra.sh: another instance is running, waiting..."
  flock 9
fi

# Redirect all output to the log file AND keep it on stdout.
# Process substitution (>(tee ...)) needs /dev/fd which isn't always
# available when bash is exec'd by /sbin/init early in boot. Use plain
# redirect + a side-channel tee for live tailing instead.
exec >>"$LOG" 2>&1

echo "==> $(date -u) init-extra.sh starting (pid $$)"

if [ ! -d /persistent ]; then
  echo "ERROR: /persistent not mounted; sidecar is required for build-agent"
  exit 1
fi

# --- Sidecar layout (first-boot bootstrap) ---
for d in build asdf ssh-user ssh-host hex mix; do
  mkdir -p "/persistent/$d"
done

# Make sure ssh subdirs have correct perms — sshd refuses otherwise.
chmod 700 /persistent/ssh-user /persistent/ssh-host

# --- Bind-mount sidecar paths into the canonical locations ---
# /build — project clones, _build, releases
mkdir -p /build
mount --bind /persistent/build /build

# /root/.asdf — toolchain installation
mkdir -p /root/.asdf
mount --bind /persistent/asdf /root/.asdf

# /root/.ssh — deploy keys + SSH config (survives across rootfs rebuilds)
# First boot: image-bake placed authorized_keys in the rootfs /root/.ssh.
# Seed the sidecar with it BEFORE the bind so the host can still SSH in
# after the bind takes over.
mkdir -p /root/.ssh
if [ -f /root/.ssh/authorized_keys ] && [ ! -f /persistent/ssh-user/authorized_keys ]; then
  cp -p /root/.ssh/authorized_keys /persistent/ssh-user/authorized_keys
fi
mount --bind /persistent/ssh-user /root/.ssh
chmod 700 /root/.ssh
chmod 600 /root/.ssh/authorized_keys 2>/dev/null || true

# /etc/ssh — host keys (so SSH host fingerprint is stable across rootfs rebuilds)
# Only bind if the sidecar copy isn't empty (first boot needs the freshly-
# generated keys from the rootfs to seed it).
if ls /persistent/ssh-host/ssh_host_*_key >/dev/null 2>&1; then
  # Sidecar already has host keys — bind it
  mount --bind /persistent/ssh-host /etc/ssh
else
  # First boot: ensure host keys exist on rootfs, copy them to sidecar, then bind
  ssh-keygen -A >/dev/null 2>&1
  cp /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub /persistent/ssh-host/ 2>/dev/null || true
  cp -p /etc/ssh/sshd_config /persistent/ssh-host/ 2>/dev/null || true
  # Copy authorized_keys file too if it exists in rootfs (image-bake puts it there)
  if [ -f /etc/ssh/sshd_config ]; then
    cp -p /etc/ssh/sshd_config /persistent/ssh-host/
  fi
  mount --bind /persistent/ssh-host /etc/ssh
fi

# /build/.hex and /build/.mix point at the bind-mounted /build, but the
# env file sets HEX_HOME=/build/.hex and MIX_HOME=/build/.mix — make sure
# those dirs exist on the sidecar.
mkdir -p /build/.hex /build/.mix /build/releases

# --- Source the env file ---
# /etc/app.env is pushed by Ansible (build_container role) AFTER the VM
# boots. On first-boot it doesn't exist yet — that's fine for toolchain
# bootstrap (which doesn't need OPS_CENTER_URL etc.) but the daemon
# MUST NOT start without it, or the BEAM picks up short-name distribution
# and missing INTERNAL_API_TOKEN and never claims any builds.
HAVE_ENV=0
if [ -f /etc/app.env ]; then
  set -a
  . /etc/app.env
  set +a
  HAVE_ENV=1
fi

# --- Toolchain bootstrap (first boot only) ---
# The setup-toolchain.sh script lives in the rootfs (shipped by the
# build_container Ansible role's files/). It installs asdf + Erlang +
# Elixir into /root/.asdf, which is bind-mounted to the sidecar.
# Defaults match build_agent/lib/build_agent/build_pipeline.ex's
# @asdf_*_version module attributes — Ansible's build_container env
# file overrides them at runtime if needed.
: "${BUILD_ERLANG_VERSION:=28.5.0.11}"
: "${BUILD_ELIXIR_VERSION:=1.20.5-otp-28}"
: "${BUILD_NODEJS_VERSION:=22}"

if [ ! -x /root/.asdf/bin/asdf ] || [ ! -d "/root/.asdf/installs/erlang/${BUILD_ERLANG_VERSION}" ]; then
  echo "==> First-boot toolchain bootstrap (this takes ~10 min for Erlang ${BUILD_ERLANG_VERSION} compile)"
  if [ -x /usr/local/sbin/setup-toolchain.sh ]; then
    /usr/local/sbin/setup-toolchain.sh \
      "${BUILD_ERLANG_VERSION}" \
      "${BUILD_ELIXIR_VERSION}" \
      "${BUILD_NODEJS_VERSION}"
  else
    echo "WARNING: /usr/local/sbin/setup-toolchain.sh not found in image"
  fi
fi

# Make asdf available to subsequent commands
export PATH="/root/.asdf/shims:/root/.asdf/bin:$PATH"
. /root/.asdf/asdf.sh 2>/dev/null || true

# --- Git URL rewrites (HTTPS → SSH via deploy keys) ---
# Mix resolves `github:` deps as HTTPS. We have deploy keys for each repo
# but no HTTPS credentials, so we rewrite the HTTPS prefix to the SSH
# host alias that is already wired up in /root/.ssh/config.
# /root/.gitconfig is on the ephemeral rootfs so this must run every boot.
git config --global \
  "url.git@github-ops_center_runtime:your-org/ops_center_runtime.insteadOf" \
  "https://github.com/your-org/ops_center_runtime"

# --- Global ASDF version fallbacks ---
# B-058: must use the same versions as the toolchain bootstrap above,
# not hardcoded values. If the build_agent's mix.exs bumps the Elixir
# requirement (e.g. ~> 1.19 → ~> 1.20), the env vars in
# build-agent.env.j2 provide the updated versions. The fallback here
# uses the same env vars so a toolchain update propagates on the
# next systemd restart without a manual asdf global.
#
# The setup-toolchain.sh script (called at bootstrap above) installs
# these exact versions if they aren't already on the sidecar. After
# that, asdf global activates them. This is the bridge between
# "first-boot bootstrap" and "every-boot activation."
asdf global elixir "${BUILD_ELIXIR_VERSION}" 2>/dev/null || true
asdf global erlang "${BUILD_ERLANG_VERSION}" 2>/dev/null || true
asdf global nodejs "${BUILD_NODEJS_VERSION}" 2>/dev/null || true

# If asdf can't find the global version, the bootstrap above installed
# it but asdf might not recognize it yet. Reshim and retry.
if ! asdf current elixir 2>/dev/null | grep -q "${BUILD_ELIXIR_VERSION}"; then
  asdf reshim elixir 2>/dev/null || true
  asdf global elixir "${BUILD_ELIXIR_VERSION}" 2>/dev/null || true
fi
if ! asdf current erlang 2>/dev/null | grep -q "${BUILD_ERLANG_VERSION}"; then
  asdf reshim erlang 2>/dev/null || true
  asdf global erlang "${BUILD_ERLANG_VERSION}" 2>/dev/null || true
fi

# --- Configure SSH for GitHub clones (one-time, per-project) ---
# The deploy keys themselves arrive via fusebox-ctl push-env or scp; this
# script only writes the SSH config that wires them up.
if [ ! -f /root/.ssh/config ]; then
  echo "==> Writing default /root/.ssh/config (deploy keys must be scp'd in separately)"
  cat > /root/.ssh/config <<'SSHCFG'
Host github.com
  User git
  IdentityFile /root/.ssh/deploy_key_build_agent
  StrictHostKeyChecking accept-new

# Per-project aliases are added by the configure-build-agent.yml playbook
# when deploy keys are pushed.
SSHCFG
  chmod 600 /root/.ssh/config
fi

# --- Clone build_agent if not already present ---
# BUILD_AGENT_REPO_URL / BUILD_AGENT_REF come from /etc/app.env (build-agent.env.j2).
BUILD_AGENT_REF="${BUILD_AGENT_REF:-main}"
if [ ! -d /build/build_agent/.git ] && [ -n "${BUILD_AGENT_REPO_URL:-}" ]; then
  echo "==> Cloning build agent from ${BUILD_AGENT_REPO_URL}"
  cd /build
  git clone "$BUILD_AGENT_REPO_URL" build_agent || true
fi

# --- Build + start build_agent ---
if [ -d /build/build_agent ]; then
  cd /build/build_agent
  OLD_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"

  # Check out the configured ref (tag or branch; idempotent — HEAD tells us
  # whether anything changed)
  git fetch --tags --force origin "$BUILD_AGENT_REF" >/dev/null 2>&1 &&
    git checkout --force --detach FETCH_HEAD >/dev/null 2>&1 || true
  NEW_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"

  RELEASE_DIR=/build/build_agent/_build/prod/rel/build_agent
  RELEASE_BIN="${RELEASE_DIR}/bin/build_agent"
  RELEASE_STAMP="${RELEASE_DIR}/.git-head"

  # Rebuild if _build is missing or the release was built from another commit.
  # The stamp was added after the persistent build sidecar already existed in
  # production, so a missing stamp also forces one rebuild.
  if [ ! -x "$RELEASE_BIN" ] || [ ! -f "$RELEASE_STAMP" ] || [ "$(cat "$RELEASE_STAMP" 2>/dev/null)" != "$NEW_HEAD" ]; then
    echo "==> Building build_agent release"
    if [ -n "$OLD_HEAD" ] && [ "$OLD_HEAD" != "$NEW_HEAD" ]; then
      echo "==> build_agent checkout advanced ${OLD_HEAD} -> ${NEW_HEAD}"
    fi
    export MIX_ENV=prod
    mix local.hex --force >/dev/null 2>&1
    mix local.rebar --force >/dev/null 2>&1
    mix deps.get --only prod
    mix compile
    mix release --overwrite
    echo "$NEW_HEAD" > "$RELEASE_STAMP"
  fi

  # Refuse to start the daemon if /etc/app.env never showed up — without
  # OPS_CENTER_URL / INTERNAL_API_TOKEN / RELEASE_NODE the BEAM comes up
  # mis-configured and silently fails to claim builds. Ansible pushes
  # the env file and re-runs us — leaving the daemon down on this pass
  # means the second pass (with env present) starts cleanly.
  if [ "$HAVE_ENV" != "1" ]; then
    echo "==> /etc/app.env missing — skipping daemon start. Ansible's env-push step will re-run this script."
  else
    # Stop any leftover daemon (force-kill in case `release stop` can't
    # find it because of name mismatch from a prior env-less start)
    /build/build_agent/_build/prod/rel/build_agent/bin/build_agent stop 2>/dev/null || true
    pkill -9 -f "build_agent.*beam.smp" 2>/dev/null || true
    pkill -9 -f "build_agent.*run_erl" 2>/dev/null || true
    sleep 1

    # Start fresh
    export RELEASE_TMP=/tmp/build_agent
    mkdir -p "$RELEASE_TMP"
    echo "==> Starting build_agent daemon"
    /build/build_agent/_build/prod/rel/build_agent/bin/build_agent daemon || \
      echo "WARNING: build_agent daemon failed to start"
  fi
else
  echo "WARNING: /build/build_agent does not exist (deploy key missing?). build_agent will not be started."
fi

echo "==> $(date -u) init-extra.sh done"

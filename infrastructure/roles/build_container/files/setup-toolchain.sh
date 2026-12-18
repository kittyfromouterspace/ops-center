#!/bin/bash
# Setup script for the Alpine build VM.
# Installs asdf + Erlang/Elixir/Node toolchain.
# Idempotent — safe to run multiple times (skips already-installed versions).
#
# Usage: setup-toolchain.sh <erlang_version> <elixir_version> <nodejs_version>
#
# Erlang is compiled from source against musl libc, producing musl-linked
# BEAM and NIFs. This matches the Alpine runtime VMs.

set -e

ERLANG_VERSION="${1:?Usage: setup-toolchain.sh <erlang> <elixir> <nodejs>}"
ELIXIR_VERSION="${2:?}"
NODEJS_VERSION="${3:?}"

export HOME=/root
export PATH="/root/.asdf/shims:/root/.asdf/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# --- Install build dependencies ---
echo "==> Installing Alpine build dependencies..."
apk add --no-cache \
  autoconf \
  ncurses-dev \
  openssl-dev \
  dpkg-dev \
  perl \
  perl-utils \
  linux-headers \
  pkgconf \
  bubblewrap \
  setpriv

# --- Install asdf ---
# Check for the asdf binary specifically, not just the directory — when
# /root/.asdf is bind-mounted to an empty sidecar dir, the directory
# exists but is empty. git clone into a non-empty (even bind-empty) dir
# fails, so use a sentinel.
if [ ! -x /root/.asdf/bin/asdf ]; then
  echo "==> Installing asdf..."
  # git clone refuses to clone INTO a non-empty existing dir. Bind-mount
  # provides /root/.asdf as an existing dir even when empty. Clone into
  # a temp location then copy contents in.
  if [ -d /root/.asdf ]; then
    git clone https://github.com/asdf-vm/asdf.git /tmp/asdf-stage --branch "${ASDF_VERSION:-v0.15.0}"
    cp -a /tmp/asdf-stage/. /root/.asdf/
    rm -rf /tmp/asdf-stage
  else
    git clone https://github.com/asdf-vm/asdf.git /root/.asdf --branch "${ASDF_VERSION:-v0.15.0}"
  fi
fi

# Ensure asdf is on PATH for this script and future logins
# Add to both .bashrc (bash) and .profile (ash/login shells on Alpine)
if ! grep -q 'asdf.sh' /root/.bashrc 2>/dev/null; then
  echo '. /root/.asdf/asdf.sh' >> /root/.bashrc
fi
if ! grep -q 'asdf.sh' /root/.profile 2>/dev/null; then
  echo 'export PATH="/root/.asdf/shims:/root/.asdf/bin:$PATH"' >> /root/.profile
fi

. /root/.asdf/asdf.sh

# --- Add plugins ---
asdf plugin add erlang 2>/dev/null || true
asdf plugin add elixir 2>/dev/null || true
# Node.js is installed via Alpine apk (musl-native), NOT asdf (glibc binaries)

# --- Set .tool-versions ---
cat > /root/.tool-versions <<TV
erlang ${ERLANG_VERSION}
elixir ${ELIXIR_VERSION}
TV

# --- Install Erlang (compiled from source, musl-linked) ---
if [ ! -d "/root/.asdf/installs/erlang/${ERLANG_VERSION}" ]; then
  echo "==> Compiling Erlang ${ERLANG_VERSION} (this takes 5-10 minutes)..."
  KERL_CONFIGURE_OPTIONS="--without-javac --without-odbc --without-wx --without-debugger --without-observer --without-et --disable-hipe" \
    asdf install erlang "${ERLANG_VERSION}"
  echo "==> Erlang ${ERLANG_VERSION} installed (musl-linked)"
else
  echo "==> Erlang ${ERLANG_VERSION} already installed"
fi

# --- Install Elixir ---
if [ ! -d "/root/.asdf/installs/elixir/${ELIXIR_VERSION}" ]; then
  echo "==> Installing Elixir ${ELIXIR_VERSION}..."
  asdf install elixir "${ELIXIR_VERSION}"
else
  echo "==> Elixir ${ELIXIR_VERSION} already installed"
fi

# --- Node.js ---
# Alpine repo has Node.js with musl support; asdf-nodejs plugin downloads
# glibc binaries from nodejs.org which fail to run on Alpine. We need both:
#  (a) Alpine's apk-installed node so projects actually have a working node
#  (b) The asdf-nodejs *plugin* installed so `asdf install` in a project
#      whose .tool-versions lists `nodejs <version>` doesn't fail with
#      "nodejs plugin is not installed"
#  (c) A pre-installed /root/.asdf/installs/nodejs/<v>/ symlinked to the
#      Alpine system node so asdf considers the version "installed" and
#      doesn't try to download a glibc binary on `asdf install`
echo "==> Ensuring Node.js via Alpine repos (not asdf downloads)..."
apk add --no-cache nodejs npm

# Add the asdf-nodejs plugin (so .tool-versions parses cleanly) but
# don't let asdf actually try to install — we pre-stage the installs dir
# with a symlink to the Alpine binary.
asdf plugin add nodejs 2>/dev/null || true

# Pre-stage every nodejs version we expect a project to ask for, plus the
# pinned build label ($NODEJS_VERSION) so `asdf global nodejs` resolves. asdf
# considers a version "installed" iff the installs/<plugin>/<version>/
# directory exists. Pointing bin/node at the Alpine system binary means
# every shim resolves to the working musl-linked node, and `asdf install`
# is a no-op rather than a failed download.
for nv in 22 22.11.0 22.14.0 "$NODEJS_VERSION"; do
  install_dir="/root/.asdf/installs/nodejs/${nv}"
  if [ ! -d "$install_dir" ]; then
    mkdir -p "$install_dir/bin"
    ln -sf /usr/bin/node "$install_dir/bin/node"
    ln -sf /usr/bin/npm  "$install_dir/bin/npm"
    [ -x /usr/bin/npx ] && ln -sf /usr/bin/npx "$install_dir/bin/npx"
  fi
done

# Reshim so asdf knows about the pre-staged versions
/root/.asdf/bin/asdf reshim nodejs 2>/dev/null || true

# --- Verify toolchain ---
echo "==> Verifying toolchain..."
echo "  Erlang: $(erl -noshell -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().')"
echo "  Elixir: $(elixir --version | tail -1)"
echo "  Node: $(node --version 2>/dev/null || echo 'using Alpine system node')"

# Verify musl linkage
BEAM=$(find /root/.asdf/installs/erlang/${ERLANG_VERSION}/erts-*/bin -name beam.smp 2>/dev/null | head -1)
if [ -n "$BEAM" ] && file "$BEAM" | grep -q "ld-musl"; then
  echo "  BEAM: musl-linked ✓"
else
  echo "  WARNING: BEAM may not be musl-linked"
fi

echo "==> Toolchain setup complete"

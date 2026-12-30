#!/bin/sh
# Reference shim: static sites need none (B-5432). When a static repository
# ships no executable bin/<slug>, the build writes the platform start script
# (ops-center-builder priv/static_site/start.sh): nginx with /health, no
# folder listings, bin/ and dot files hidden, and the in-VM heartbeat.
#
# Ship your own bin/<slug> only to change how the site is served. It must
# implement `daemon` and `stop`, write the server's pid to /run/app.pid, and
# send the heartbeat itself (see the platform script); without a heartbeat
# the control plane holds the site at await_heartbeat.
echo "static sites use the platform start script; see docs/profiles.md" >&2
exit 2

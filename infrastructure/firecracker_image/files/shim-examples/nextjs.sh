#!/bin/sh
# Reference shim: bin/<app> for Next.js (standalone output).
# Assumes the artifact the builder's :nextjs profile assembles, at /opt/app:
#   server.js at the root; with Prisma, prisma/schema.prisma, prisma/migrations
#   and the Prisma CLI under node_modules/prisma; optionally the bundled
#   queue worker at dist/queue-worker.js.
# The guest has nodejs but no npm, so there is no npx: run the CLI with node.
# PORT/NODE_ENV/DATABASE_URL arrive via /etc/app.env.
# Ship it as bin/<slug> in the repository (the builder copies bin/ into the
# artifact). The host runs `sh /opt/app/bin/migrate` as a separate file and
# never `bin/<slug> migrate`: put the `migrate)` branch below into bin/migrate.
case "$1" in
  migrate)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app || exit 1
    [ -f prisma/schema.prisma ] || exit 0
    exec node node_modules/prisma/build/index.js migrate deploy
    ;;
  daemon)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app || exit 1
    PORT="${PORT:-3000}" HOSTNAME=0.0.0.0 nohup node server.js >/var/log/app.log 2>&1 &
    echo $! > /run/app.pid
    if [ -f dist/queue-worker.js ]; then
      nohup node dist/queue-worker.js >/var/log/worker.log 2>&1 &
      echo $! > /run/worker.pid
    fi
    ;;
  stop)
    for pid in /run/app.pid /run/worker.pid; do
      [ -f "$pid" ] && kill "$(cat "$pid")" 2>/dev/null
      rm -f "$pid"
    done
    ;;
esac

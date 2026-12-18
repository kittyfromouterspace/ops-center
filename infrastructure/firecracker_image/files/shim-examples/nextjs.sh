#!/bin/sh
# Reference shim: bin/<app> for Next.js (standalone output).
# Assumes the artifact is the assembled standalone tree at /opt/app
# (server.js at root). PORT/NODE_ENV arrive via /etc/app.env.
case "$1" in
  migrate)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app && npx prisma migrate deploy
    ;;
  daemon)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app && PORT="${PORT:-3000}" HOSTNAME=0.0.0.0 nohup node server.js >/var/log/app.log 2>&1 &
    echo $! > /run/app.pid
    ;;
  stop)
    [ -f /run/app.pid ] && kill $(cat /run/app.pid) 2>/dev/null
    ;;
esac

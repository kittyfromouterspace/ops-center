#!/bin/sh
# Reference shim: bin/<app> for static sites. No prestart/migrate.
case "$1" in
  daemon)
    PORT="${PORT:-8080}"
    nohup python3 -m http.server "$PORT" --bind 0.0.0.0 --directory /opt/app >/var/log/app.log 2>&1 &
    echo $! > /run/app.pid
    ;;
  stop)
    [ -f /run/app.pid ] && kill $(cat /run/app.pid) 2>/dev/null
    ;;
esac

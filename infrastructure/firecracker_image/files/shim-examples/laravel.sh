#!/bin/sh
# Reference shim: bin/<app> for Laravel (php-fpm + nginx in guest).
# Contract: daemon forks + writes /run/app.pid (the NGINX pid — the
# HTTP-facing process whose liveness tracks the stack), stop is
# graceful, prestart regenerates Laravel's config cache in-guest
# (config is env-dependent per server, so it can never be baked).
# The project ships nginx.conf. php-fpm pool must set clear_env=no
# so workers see the sourced /etc/app.env.
#
# Background work (optional, delete what the app does not use):
# - Queue: Horizon (or `queue:work`) in a restart loop. Fusebox only
#   supervises /run/app.pid, so the loop keeps the worker alive.
# - Scheduler: `schedule:work` runs on EVERY replica. Give tasks that
#   must run once `->onOneServer()` (needs a shared cache store, so set
#   CACHE_STORE=redis) and long ones `->withoutOverlapping()`.
keep_running() {
  # keep_running <pidfile> <command...>: restart the command when it exits.
  pidfile=$1; shift
  ( while :; do "$@"; sleep 5; done ) &
  echo $! > "$pidfile"
}

case "$1" in
  prestart)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app && php artisan config:cache && php artisan route:cache && php artisan view:cache
    ;;
  migrate)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app && php artisan migrate --force
    ;;
  daemon)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app
    php-fpm84 --nodaemonize &
    echo $! > /run/app-fpm.pid
    keep_running /run/app-horizon.pid php artisan horizon
    keep_running /run/app-schedule.pid php artisan schedule:work
    nginx -c /opt/app/nginx.conf -g 'daemon off;' &
    echo $! > /run/app.pid
    ;;
  stop)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    [ -f /run/app.pid ] && kill $(cat /run/app.pid) 2>/dev/null
    # Stop the loops first so nothing restarts them; horizon:terminate
    # then tells Horizon to finish its current jobs and exit.
    for f in /run/app-schedule.pid /run/app-horizon.pid; do
      [ -f "$f" ] && kill $(cat "$f") 2>/dev/null
    done
    (cd /opt/app && timeout 60 php artisan horizon:terminate) 2>/dev/null
    pkill -f 'artisan schedule:work' 2>/dev/null
    sleep 2
    [ -f /run/app-fpm.pid ] && kill $(cat /run/app-fpm.pid) 2>/dev/null
    ;;
esac

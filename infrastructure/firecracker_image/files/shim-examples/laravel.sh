#!/bin/sh
# Reference shim: bin/<app> for Laravel (php-fpm + nginx in the guest).
#
# Install in the app repo:
#   bin/<slug>     this file, mode 755 (<slug> = the project's release name)
#   bin/prestart   laravel-prestart.sh, mode 755 (the host runs it directly;
#                  a non-zero exit stops the start)
#   bin/migrate    laravel-migrate.sh (the host runs `sh bin/migrate` on the
#                  first VM of a version; a non-zero exit stops the start)
#   nginx.conf     laravel-nginx.conf (listens on the project port, serves
#                  /opt/app/public, tells PHP the request is https and takes
#                  the client address from HAProxy's X-Forwarded-For)
#   php-fpm.conf   a pool listening on 127.0.0.1:9000 with `clear_env = no`
#                  (workers must see the environment this shim starts with)
#
# Contract (Fusebox generic restart): `daemon` forks and writes a live pid
# to /run/app.pid within 60 s (nginx's: the HTTP-facing process), `stop` is
# graceful. The host's working directory is /root, so everything cds.
#
# Environment: OpsCenter writes plain values to /etc/app.env (single-quoted:
# source it, never grep it). Secrets bound as "bundle" come only through the
# runtime (composer package ops-center/runtime): `opscenter-runtime-exec`
# fetches the bundle once and execs the command with it, so every process
# started under it (fpm, Horizon, scheduler, heartbeat) inherits it and
# Bootstrap::run() in bootstrap/app.php skips its own fetch. Without the
# runtime, processes see /etc/app.env only.
#
# No `config:cache`: it would write every secret into
# bootstrap/cache/config.php, and prestart runs without the bundle, so the
# cached config would lack the bundle's values. Laravel then reads its
# config from the environment on each request.
#
# Logs: OpsCenter sets LOG_CHANNEL=opscenter; the runtime defines that
# channel (UDP syslog to the host, which forwards to VictoriaLogs).
#
# Queue workers, Horizon and Reverb are NOT started here. Declare them as
# background processes in OpsCenter (set_process, docs/background-processes.md):
# the guest supervisor runs, restarts and gracefully stops them, and OpsCenter
# shows their state and alerts when they are down or flapping. For example:
#   set_process(project: "example_app", name: "horizon", stop_seconds: 90,
#     argv: ["vendor/bin/opscenter-runtime-exec", "php", "artisan", "horizon"])
# Put opscenter-runtime-exec first in argv when the process needs the bundle's
# secrets. No horizon:terminate or queue:restart is needed on deploy: new
# versions start in new VMs.
#
# The scheduler is not started here either. Declare it as one command cron in
# OpsCenter (docs/crons.md): `php artisan schedule:run` every minute,
# timeout_s 120, overlap allow. The control plane then runs it in exactly
# one VM, so `->onOneServer()` is unnecessary (harmless); long tasks still
# want `->withoutOverlapping()`, which needs CACHE_STORE=redis.
#
# The heartbeat and metrics loops below stay in the shim: they are part of
# the app's runtime contract, not app work.

load_env() {
  set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
}

keep_running() {
  # keep_running <pidfile> <command...>: restart the command when it exits.
  pidfile=$1; shift
  ( while :; do "$@"; sleep 5; done ) &
  echo $! > "$pidfile"
}

case "$1" in
  prestart)
    load_env
    cd /opt/app && php artisan route:cache && php artisan view:cache
    ;;
  migrate)
    load_env
    cd /opt/app && php artisan migrate --force
    ;;
  daemon)
    load_env
    cd /opt/app
    if [ -x vendor/bin/opscenter-runtime-exec ]; then
      vendor/bin/opscenter-runtime-exec sh "$0" services
    else
      sh "$0" services
    fi
    ;;
  services)
    # Started by `daemon`, with the bundle in the environment.
    cd /opt/app
    php-fpm --nodaemonize --fpm-config /opt/app/php-fpm.conf &
    echo $! > /run/app-fpm.pid
    keep_running /run/app-heartbeat.pid php artisan opscenter:heartbeat --interval=60
    keep_running /run/app-metrics.pid php artisan opscenter:metrics --interval=60
    nginx -c /opt/app/nginx.conf -g 'daemon off;' &
    echo $! > /run/app.pid
    ;;
  stop)
    load_env
    [ -f /run/app.pid ] && kill $(cat /run/app.pid) 2>/dev/null
    # Background processes were already stopped by the host (procsup
    # stop-all) before this runs. End the loops first so nothing restarts them.
    for f in /run/app-heartbeat.pid /run/app-metrics.pid; do
      [ -f "$f" ] && kill $(cat "$f") 2>/dev/null
    done
    pkill -f 'artisan (opscenter:heartbeat|opscenter:metrics)' 2>/dev/null
    sleep 2
    [ -f /run/app-fpm.pid ] && kill $(cat /run/app-fpm.pid) 2>/dev/null
    ;;
esac

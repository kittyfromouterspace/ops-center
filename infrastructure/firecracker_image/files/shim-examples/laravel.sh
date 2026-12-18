#!/bin/sh
# Reference shim: bin/<app> for Laravel (php-fpm + nginx in guest).
# Contract: daemon forks + writes /run/app.pid (the NGINX pid — the
# HTTP-facing process whose liveness tracks the stack), stop is
# graceful, prestart regenerates Laravel's config cache in-guest
# (config is env-dependent per server, so it can never be baked).
# The project ships nginx.conf. php-fpm pool must set clear_env=no
# so workers see the sourced /etc/app.env.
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
    php-fpm84 --nodaemonize &
    echo $! > /run/app-fpm.pid
    nginx -c /opt/app/nginx.conf -g 'daemon off;' &
    echo $! > /run/app.pid
    ;;
  stop)
    [ -f /run/app.pid ] && kill $(cat /run/app.pid) 2>/dev/null
    sleep 2
    [ -f /run/app-fpm.pid ] && kill $(cat /run/app-fpm.pid) 2>/dev/null
    ;;
esac

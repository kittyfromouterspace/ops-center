#!/bin/sh
# Reference shim: bin/<app> for Flask (gunicorn).
# FLASK_APP env (from project config) names the module:attr target,
# default wsgi:app. Dependencies live in /opt/app/_deps (pip --target
# path) or /opt/app/.venv (uv path) — both are put on PYTHONPATH.
case "$1" in
  migrate)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app && flask db upgrade
    ;;
  daemon)
    set -a; [ -f /etc/app.env ] && . /etc/app.env; set +a
    cd /opt/app
    PYTHONPATH="/opt/app/_deps:/opt/app/.venv/lib/python3.12/site-packages:${PYTHONPATH:-}" \
      nohup gunicorn --bind "0.0.0.0:${PORT:-8000}" --workers "${WEB_CONCURRENCY:-2}" \
      "${FLASK_APP:-wsgi:app}" >/var/log/app.log 2>&1 &
    echo $! > /run/app.pid
    ;;
  stop)
    [ -f /run/app.pid ] && kill $(cat /run/app.pid) 2>/dev/null
    ;;
esac

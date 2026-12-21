#!/bin/sh
# Copy to bin/prestart (mode 755); set APP to the project's release name (its slug): the host agent runs
# /opt/app/bin/prestart directly, never `bin/$APP prestart`.
APP=myapp
exec /opt/app/bin/"$APP" prestart

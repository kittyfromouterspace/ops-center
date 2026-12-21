#!/bin/sh
# Copy to bin/migrate; set APP to the project's release name (its slug): the host agent runs
# `sh /opt/app/bin/migrate`, never `bin/$APP migrate`. A non-zero exit
# stops the start.
APP=myapp
exec /opt/app/bin/"$APP" migrate

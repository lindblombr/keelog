#!/bin/bash
# WI-007 launch smoke (v2): launch via Launch Services so the window (and
# therefore the container bootstrap) actually runs; verify keelog.db lands
# in the sandbox container with schema stamped + taxonomy seeded.
cd "$(dirname "$0")/.."
CONTAINER="$HOME/Library/Containers/com.keelog.app/Data/Library/Application Support/Keelog"
DB="$CONTAINER/keelog.db"
[ -f "$DB" ] && rm -f "$DB" "$DB-wal" "$DB-shm"
open -n ./DerivedData/Build/Products/Debug/Keelog.app
sleep 8
APP_PID="$(pgrep -f "$(pwd)/DerivedData/Build/Products/Debug/Keelog.app/Contents/MacOS/Keelog" | head -1 || true)"
if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null; then
  echo "ALIVE (pid $APP_PID)"
else
  echo "NOT RUNNING"
fi
if [ -f "$DB" ]; then
  echo "DB present"
  sqlite3 "$DB" "select 'tables='||count(*) from sqlite_master where type='table'; select 'schema='||value from meta where key='schema_version'; select 'task_codes='||count(*) from task_codes; select 'jobs='||count(*) from jobs;"
else
  echo "NO DB at $DB"
fi
[ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null
sleep 1
log show --last 1m --predicate 'process == "Keelog" AND subsystem == "com.keelog.app"' --style compact 2>/dev/null | tail -12

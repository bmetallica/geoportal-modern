#!/bin/bash
# Wartet auf einen TCP-Endpunkt. Ersetzt docker/geoportal/wait_db.sh der
# Altversion, zusaetzlich mit Zeitlimit statt Endlosschleife.
set -euo pipefail

host="$1"; port="$2"; timeout="${3:-90}"; label="${4:-$host:$port}"
start=$(date +%s)

until nc -z "$host" "$port" 2>/dev/null; do
    now=$(date +%s)
    if [ $(( now - start )) -ge "$timeout" ]; then
        echo "FEHLER: $label nach ${timeout}s nicht erreichbar" >&2
        exit 1
    fi
    sleep 1
done
echo "$label ist erreichbar"

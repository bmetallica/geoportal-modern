#!/bin/bash
# Startet den Browsertest in einem Container mit Chromium.
# Screenshots landen unter tests/browser/shots/.
set -euo pipefail
DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
BASE="${GEOPORTAL_TEST_URL:-http://192.168.66.23:8100}"
mkdir -p "$DIR/shots"
# Zugangsdaten ueber die Umgebung, damit ein geaendertes Passwort nicht im
# Test steht: GEOPORTAL_TEST_USER / GEOPORTAL_TEST_PASSWORD
docker run --rm --network host \
    -e GEOPORTAL_TEST_USER="${GEOPORTAL_TEST_USER:-root}" \
    -e GEOPORTAL_TEST_PASSWORD="${GEOPORTAL_TEST_PASSWORD:-root}" \
    -v "$DIR:/tests:ro" -v "$DIR/shots:/shots" \
    geoportal-browsertest /tests/browser_test.py --base "$BASE" "$@"

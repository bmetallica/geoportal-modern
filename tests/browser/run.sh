#!/bin/bash
# Startet den Browsertest in einem Container mit Chromium.
# Screenshots landen unter tests/browser/shots/.
set -euo pipefail
DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
BASE="${GEOPORTAL_TEST_URL:-http://192.168.66.23:8100}"
mkdir -p "$DIR/shots"
docker run --rm --network host \
    -v "$DIR:/tests:ro" -v "$DIR/shots:/shots" \
    geoportal-browsertest /tests/browser_test.py --base "$BASE" "$@"

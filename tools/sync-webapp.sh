#!/usr/bin/env bash
# Mirror the webapp source tree into the app's static dir so it ships inside
# the app package. The repo-root webapp/ is the ONLY source; this script is
# the only writer of bucket_roller/appserver/static/webapp/. Harness test 50
# fails if the two trees drift (run this after editing anything under webapp/).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO_ROOT/webapp"
DST="$REPO_ROOT/bucket_roller/appserver/static/webapp"
[[ -d "$SRC" ]] || { echo "ERROR: $SRC missing" >&2; exit 1; }
rm -rf "$DST"
mkdir -p "$DST"
cp -a "$SRC/." "$DST/"
echo "synced webapp/ -> bucket_roller/appserver/static/webapp/"

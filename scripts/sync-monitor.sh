#!/bin/sh
# sync-monitor.sh — copy the health-alert monitor from gossling-monorepo.
#
# monitor/health-alert.sh and monitor/Dockerfile are copies of the files in
# gossling-monorepo/monitor/ (the source of truth; decision in bead
# gossling-monorepo-bkl.3: copy, no shared image). This script makes the copy,
# puts a one-line origin header into each file and records the SHA-256 of the
# result in monitor/health-alert.sha256. test/health-alert-monitor.test.js
# fails when a copy is edited by hand or is out of step with the recorded hash.
#
# Usage: make sync-monitor            (source: ../gossling-monorepo/monitor)
#        MONITOR_SRC=/path/to/monitor make sync-monitor
set -eu

REPO_DIR=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
SRC=${MONITOR_SRC:-$REPO_DIR/../gossling-monorepo/monitor}
DEST=$REPO_DIR/monitor
HEADER='Copy of gossling-monorepo/monitor/%s; edit the source and run make sync-monitor.'

for f in health-alert.sh Dockerfile; do
  [ -f "$SRC/$f" ] || { echo "Error: $SRC/$f not found (set MONITOR_SRC)" >&2; exit 1; }
done

# health-alert.sh: keep the shebang on line 1, header on line 2.
{
  sed -n 1p "$SRC/health-alert.sh"
  printf "# $HEADER\n" health-alert.sh
  sed 1d "$SRC/health-alert.sh"
} > "$DEST/health-alert.sh"
chmod 0755 "$DEST/health-alert.sh"

# Dockerfile: header on line 1.
{
  printf "# $HEADER\n" Dockerfile
  cat "$SRC/Dockerfile"
} > "$DEST/Dockerfile"

# .dockerignore is copied as is when the source has one.
[ -f "$SRC/.dockerignore" ] && cp "$SRC/.dockerignore" "$DEST/.dockerignore"

(cd "$DEST" && sha256sum health-alert.sh Dockerfile > health-alert.sha256)
echo "monitor synced from $SRC:"
cat "$DEST/health-alert.sha256"

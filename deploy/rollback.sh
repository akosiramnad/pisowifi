#!/bin/sh
#
# Undo deploy/install.sh - stop and disable the pisowifi service.
#
# Run ON THE ROUTER as root.
#
set -e

SERVICE=/etc/init.d/pisowifi

say() { echo "[rollback] $*"; }
die() { echo "[rollback] ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "must run as root"

say "stopping pisowifi"
"$SERVICE" stop 2>/dev/null || true
"$SERVICE" disable 2>/dev/null || true

say "rollback complete: pisowifi service stopped and disabled"
say "To reinstall: sh /tmp/install.sh /tmp/pisowifi"
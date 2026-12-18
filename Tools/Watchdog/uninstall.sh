#!/bin/sh
# Idempotently unloads and removes the PinnaceHost LaunchAgent watchdog for the current user.
# Usage: uninstall.sh [--dry-run]
set -eu

LABEL="com.pinnace.host.watchdog"
SUPPORT_DIR="${HOME}/Library/Application Support/PinnaceWatchdog"
DEST_SCRIPT="${SUPPORT_DIR}/pinnace-watchdog.sh"
DEST_PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
UID_NUM=$(id -u)
DRY_RUN=0

if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
elif [ -n "${1:-}" ]; then
  echo "Usage: $0 [--dry-run]" >&2
  exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
  echo "[dry-run] Would run: launchctl bootout gui/${UID_NUM}/${LABEL} (ignore if unloaded)"
  echo "[dry-run] Would remove: ${DEST_PLIST}"
  echo "[dry-run] Would remove: ${DEST_SCRIPT}"
  exit 0
fi

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
rm -f "${DEST_PLIST}" "${DEST_SCRIPT}"

echo "Unloaded and removed ${LABEL}."

#!/bin/sh
# Idempotently installs the standalone PinnaceHost LaunchAgent watchdog for the current user.
# Usage: install.sh [--dry-run]
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SRC_SCRIPT="${SCRIPT_DIR}/pinnace-watchdog.sh"
SRC_PLIST="${SCRIPT_DIR}/com.pinnace.host.watchdog.plist"

LABEL="com.pinnace.host.watchdog"
SUPPORT_DIR="${HOME}/Library/Application Support/PinnaceWatchdog"
DEST_SCRIPT="${SUPPORT_DIR}/pinnace-watchdog.sh"
LOG_DIR="${HOME}/Library/Logs/PinnaceWatchdog"
AGENTS_DIR="${HOME}/Library/LaunchAgents"
DEST_PLIST="${AGENTS_DIR}/${LABEL}.plist"
UID_NUM=$(id -u)
DRY_RUN=0

if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
elif [ -n "${1:-}" ]; then
  echo "Usage: $0 [--dry-run]" >&2
  exit 2
fi

if [ ! -f "${SRC_SCRIPT}" ] || [ ! -f "${SRC_PLIST}" ]; then
  echo "Missing watchdog source files in ${SCRIPT_DIR}" >&2
  exit 1
fi

TMP_PLIST=$(mktemp)
trap 'rm -f "${TMP_PLIST}"' EXIT INT TERM
sed "s|/Users/__USER__|${HOME}|g" "${SRC_PLIST}" > "${TMP_PLIST}"
plutil -lint "${TMP_PLIST}" >/dev/null
sh -n "${SRC_SCRIPT}"

if [ "${DRY_RUN}" -eq 1 ]; then
  echo "[dry-run] Would create ${SUPPORT_DIR}, ${LOG_DIR}, ${AGENTS_DIR}"
  echo "[dry-run] Would install script -> ${DEST_SCRIPT}"
  echo "[dry-run] Would render and lint plist -> ${DEST_PLIST}"
  echo "[dry-run] Would run: launchctl bootout gui/${UID_NUM}/${LABEL} (ignore if unloaded)"
  echo "[dry-run] Would run: launchctl bootstrap gui/${UID_NUM} ${DEST_PLIST}"
  exit 0
fi

mkdir -p "${SUPPORT_DIR}" "${LOG_DIR}" "${AGENTS_DIR}"
cp -f "${SRC_SCRIPT}" "${DEST_SCRIPT}"
chmod 0755 "${DEST_SCRIPT}"
cp -f "${TMP_PLIST}" "${DEST_PLIST}"
chmod 0644 "${DEST_PLIST}"

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "${DEST_PLIST}"
launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true

echo "Installed and bootstrapped ${LABEL} -> ${DEST_PLIST}"

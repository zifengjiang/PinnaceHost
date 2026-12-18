#!/bin/sh
# Standalone macOS LaunchAgent watchdog for PinnaceHost.
# Strictly relaunches /Applications/PinnaceHost.app to preserve macOS Keychain ACL paths.
set -eu

APP_PATH="/Applications/PinnaceHost.app"
EXEC_PATH="/Applications/PinnaceHost.app/Contents/MacOS/PinnaceHost"
SUPPORT_DIR="${HOME}/Library/Application Support/PinnaceWatchdog"
PAUSE_SENTINEL="${SUPPORT_DIR}/paused"
LOG_DIR="${HOME}/Library/Logs/PinnaceWatchdog"
LOG_FILE="${LOG_DIR}/watchdog.log"
STATE_FILE="${LOG_DIR}/restarts.timestamps"
LOCK_DIR="${TMPDIR:-/tmp}/com.pinnace.host.watchdog.lock"

MAX_RESTARTS=5
WINDOW_SECONDS=300
MAX_LOG_BYTES=1048576

mkdir -p "${LOG_DIR}"

rotate_log_if_needed() {
  if [ -f "${LOG_FILE}" ]; then
    size=$(wc -c < "${LOG_FILE}" 2>/dev/null || echo 0)
    if [ "${size}" -ge "${MAX_LOG_BYTES}" ]; then
      mv -f "${LOG_FILE}" "${LOG_FILE}.1" 2>/dev/null || true
    fi
  fi
}

log_msg() {
  rotate_log_if_needed
  ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  printf '[%s] %s\n' "${ts}" "$1" >> "${LOG_FILE}"
}

# Pause sentinel lets an operator stop PinnaceHost manually without the watchdog fighting them.
if [ -f "${PAUSE_SENTINEL}" ]; then
  exit 0
fi

# Atomic lock with stale-lock recovery (>120s).
if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  if [ -d "${LOCK_DIR}" ]; then
    now=$(date +%s)
    mtime=$(stat -f %m "${LOCK_DIR}" 2>/dev/null || echo "${now}")
    if [ $((now - mtime)) -gt 120 ]; then
      rmdir "${LOCK_DIR}" 2>/dev/null || true
      mkdir "${LOCK_DIR}" 2>/dev/null || exit 0
    else
      exit 0
    fi
  else
    exit 0
  fi
fi
trap 'rmdir "${LOCK_DIR}" 2>/dev/null || true' EXIT INT TERM

# Never fall back to DerivedData or workspace builds; Keychain ACLs are bound to /Applications/PinnaceHost.app.
if [ ! -d "${APP_PATH}" ] || [ ! -x "${EXEC_PATH}" ]; then
  log_msg "SKIP: ${EXEC_PATH} is missing; refusing fallback launch path."
  exit 0
fi

# Fast path: process already running.
if pgrep -x "PinnaceHost" >/dev/null 2>&1; then
  exit 0
fi

# Also check exact bundle executable match in case of process name truncation.
if pgrep -f "^${EXEC_PATH}" >/dev/null 2>&1; then
  exit 0
fi

# Crash-loop protection: keep timestamps within WINDOW_SECONDS and cap restarts at MAX_RESTARTS.
now=$(date +%s)
cutoff=$((now - WINDOW_SECONDS))
recent_count=0
tmp_state="${STATE_FILE}.tmp.$$"
: > "${tmp_state}"
if [ -f "${STATE_FILE}" ]; then
  while IFS= read -r ts || [ -n "${ts}" ]; do
    case "${ts}" in
      ''|*[!0-9]*) continue ;;
    esac
    if [ "${ts}" -ge "${cutoff}" ]; then
      printf '%s\n' "${ts}" >> "${tmp_state}"
      recent_count=$((recent_count + 1))
    fi
  done < "${STATE_FILE}"
fi

if [ "${recent_count}" -ge "${MAX_RESTARTS}" ]; then
  mv -f "${tmp_state}" "${STATE_FILE}"
  log_msg "BACKOFF: ${recent_count} relaunches in the last ${WINDOW_SECONDS}s (limit ${MAX_RESTARTS}); waiting."
  exit 0
fi

printf '%s\n' "${now}" >> "${tmp_state}"
mv -f "${tmp_state}" "${STATE_FILE}"

log_msg "RELAUNCH: PinnaceHost not running; opening ${APP_PATH}."
if /usr/bin/open -g "${APP_PATH}"; then
  log_msg "OK: open -g ${APP_PATH} succeeded."
else
  rc=$?
  log_msg "ERROR: open -g ${APP_PATH} failed with exit code ${rc}."
  exit "${rc}"
fi

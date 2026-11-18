#!/usr/bin/env bash
# logging.sh - console + file logging for production scripts.
# Every script logs to /var/log/pgha/<script-name>.log (override with PGHA_LOG_DIR).

PGHA_LOG_DIR="${PGHA_LOG_DIR:-/var/log/pgha}"
PGHA_LOG_FILE=""
PGHA_TEE_PID=""

_log() { printf '%s [%-5s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2"; }
log_info()  { _log INFO "$*"; }
log_warn()  { _log WARN "$*"; }
log_error() { _log ERROR "$*"; }
log_ok()    { _log OK "$*"; }
log_step()  { _log STEP "---- $* ----"; }

# die MESSAGE [EXIT_CODE]
# Exit codes: 1 = operation failed, 2 = configuration/usage error, 3 = refused for safety reasons.
die() { log_error "$1"; exit "${2:-1}"; }

start_logging() {
  mkdir -p "$PGHA_LOG_DIR"
  chmod 750 "$PGHA_LOG_DIR"
  PGHA_LOG_FILE="$PGHA_LOG_DIR/${PGHA_SCRIPT_NAME}.log"
  exec > >(tee -a "$PGHA_LOG_FILE") 2>&1
  PGHA_TEE_PID=$!
  trap 'log_error "Command failed at line $LINENO: $BASH_COMMAND"' ERR
  trap '_pgha_on_exit $?' EXIT
  log_info "===== $PGHA_SCRIPT_NAME started on $(hostname) (log: $PGHA_LOG_FILE)"
}

_pgha_on_exit() {
  local rc=$1
  if [[ $rc -eq 0 ]]; then
    log_ok "===== $PGHA_SCRIPT_NAME completed successfully"
  else
    log_error "===== $PGHA_SCRIPT_NAME FAILED with exit code $rc (log: $PGHA_LOG_FILE)"
  fi
  # Let tee flush the last lines before the script exits.
  exec 1>&- 2>&-
  [[ -n "$PGHA_TEE_PID" ]] && wait "$PGHA_TEE_PID" 2>/dev/null
  exit "$rc"
}

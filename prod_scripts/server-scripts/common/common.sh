#!/usr/bin/env bash
# common.sh - loaded by every production script.
#
#   source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
#   pgha_init <role> "$@"
#
# Common options handled by pgha_init:
#   --config FILE   configuration file (default: production/configuration/<role>.env)
#   --yes           answer "yes" to normal confirmations (never to destructive operations)
#   --help          show the script description
# All other arguments are left in the PGHA_ARGS array for the script itself.

PGHA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGHA_SCRIPT_NAME="$(basename "$0" .sh)"
PGHA_ASSUME_YES=0
PGHA_ARGS=()

# shellcheck source=/dev/null
source "$PGHA_ROOT/common/logging.sh"
source "$PGHA_ROOT/common/validation.sh"
source "$PGHA_ROOT/common/security.sh"
source "$PGHA_ROOT/common/network-check.sh"
source "$PGHA_ROOT/common/package-manager.sh"

# Prints the comment block at the top of the calling script.
show_help() {
  sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "$0"
}

# pgha_init ROLE[|ROLE2...] [ARGS...]
pgha_init() {
  local roles="$1" config=""
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --config) config="${2:?--config requires a file path}"; shift 2 ;;
      --yes)    PGHA_ASSUME_YES=1; shift ;;
      -h|--help) show_help; exit 0 ;;
      *)        PGHA_ARGS+=("$1"); shift ;;
    esac
  done
  require_root
  start_logging
  detect_os
  ensure_base_tools
  load_config "$roles" "$config"
}

# load_config ROLES [FILE]
# Finds and loads the configuration file of this server role and checks that it really
# belongs to the expected role (prevents using another server's configuration).
load_config() {
  local roles="$1" file="$2" role found=()
  if [[ -z "$file" ]]; then
    for role in ${roles//|/ }; do
      [[ -f "$PGHA_ROOT/configuration/$role.env" ]] && found+=("$PGHA_ROOT/configuration/$role.env")
    done
    [[ ${#found[@]} -eq 1 ]] || die "Expected exactly one configuration file for role(s) '$roles' in $PGHA_ROOT/configuration/ (found ${#found[@]}). Use --config FILE" 2
    file="${found[0]}"
  fi
  [[ -f "$file" ]] || die "Configuration file not found: $file" 2
  check_secret_file "$file"
  # shellcheck source=/dev/null
  source "$file"
  [[ "|$roles|" == *"|${PGHA_ROLE:-}|"* ]] || die "Configuration file $file is for role '${PGHA_ROLE:-unknown}', expected '$roles'" 2
  PGHA_CONFIG_FILE="$file"
  log_info "Configuration: $file (role: $PGHA_ROLE)"
}

# no_extra_args : for scripts that accept only the common options.
no_extra_args() {
  [[ ${#PGHA_ARGS[@]} -eq 0 ]] || die "Unknown option(s): ${PGHA_ARGS[*]} (see --help)" 2
}

# check DESCRIPTION COMMAND [ARGS...] : validation step; failures are counted, not fatal.
PGHA_FAILURES=0
check() {
  local desc="$1"
  shift
  if "$@" >/dev/null; then
    log_ok "$desc"
  else
    log_error "$desc -> FAILED"
    PGHA_FAILURES=$((PGHA_FAILURES + 1))
  fi
}

# finish_checks : exit 1 when any check failed.
finish_checks() {
  (( PGHA_FAILURES == 0 )) || die "Validation FAILED: $PGHA_FAILURES check(s) failed" 1
  log_ok "All validation checks passed"
}

# set_config_value FILE KEY VALUE : updates (or appends) KEY='VALUE' in a configuration file.
set_config_value() {
  local file="$1" key="$2" value="$3" tmp
  backup_file "$file"
  tmp="$(mktemp)"
  awk -v k="$key" -v v="$value" -v q="'" '
    $0 ~ "^" k "=" { print k "=" q v q; done = 1; next }
    { print }
    END { if (!done) print k "=" q v q }' "$file" > "$tmp"
  install -m 600 -o root -g root "$tmp" "$file"
  rm -f "$tmp"
  log_info "Saved $key in $file"
}

# ask_values "VAR|question" ... : interactive review of configuration values.
# The configured value is the default; changes are saved to the configuration file.
# Skipped with --yes or when not running on a terminal.
ask_values() {
  local item var question answer
  if [[ "$PGHA_ASSUME_YES" == 1 || ! -t 0 ]]; then
    for item in "$@"; do var="${item%%|*}"; log_info "  $var = ${!var:-<empty>}"; done
    return 0
  fi
  echo "Review the values below. Press Enter to keep the value in [brackets]; type 'none' to clear an optional value."
  for item in "$@"; do
    var="${item%%|*}"
    question="${item#*|}"
    read -r -p "$question [${!var:-}]: " answer
    [[ -z "$answer" ]] && continue
    [[ "$answer" == none ]] && answer=""
    [[ "$answer" == "${!var:-}" ]] && continue
    printf -v "$var" '%s' "$answer"
    set_config_value "$PGHA_CONFIG_FILE" "$var" "$answer"
  done
}

# json_get JSON_TEXT PYTHON_EXPRESSION : extracts a value from JSON (variable 'd').
# Prints nothing (and succeeds) when the JSON is empty/invalid, e.g. an unreachable node.
# Example: json_get "$json" "d['role']"
json_get() {
  local py=python3
  command -v python3 >/dev/null 2>&1 || py=/usr/libexec/platform-python
  "$py" -c "import json,sys
d=json.loads(sys.argv[1])
v=$2
print('' if v is None else v)" "$1" 2>/dev/null || true
}

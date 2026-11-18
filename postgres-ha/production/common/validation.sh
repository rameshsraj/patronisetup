#!/usr/bin/env bash
# validation.sh - input validation helpers.
# is_* functions return 0/1. require_* functions take VARIABLE NAMES and stop the script
# with a clear message when a value is invalid (secrets are never printed).

is_ipv4() {
  local octet
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}
is_port()     { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
is_uint()     { [[ "$1" =~ ^[0-9]+$ ]]; }
is_yes_no()   { [[ "$1" == yes || "$1" == no ]]; }
is_version()  { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }
is_name()     { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]]; }
# Absolute path, no spaces/quotes/shell characters, no "..", not "/".
is_abs_path() { [[ "$1" =~ ^/[A-Za-z0-9._/+-]+$ && "$1" != *..* && "$1" != "/" ]]; }
# Secrets: 12-128 chars, no quotes, spaces, '$', '\', '#', ':' (safe in YAML, pgpass, keepalived).
is_secret()   { [[ "$1" =~ ^[A-Za-z0-9._@%+=,^~-]{12,128}$ ]]; }

_require() {
  local check="$1" what="$2" var
  shift 2
  for var in "$@"; do
    "$check" "${!var:-}" || die "Configuration error: $var='${!var:-}' is not $what" 2
  done
}
require_value()   { local v; for v in "$@"; do [[ -n "${!v:-}" ]] || die "Configuration error: $v is not set" 2; done; }
require_ip()      { _require is_ipv4 "a valid IPv4 address" "$@"; }
require_port()    { _require is_port "a valid TCP port (1-65535)" "$@"; }
require_uint()    { _require is_uint "a non-negative integer" "$@"; }
require_yes_no()  { _require is_yes_no "'yes' or 'no'" "$@"; }
require_version() { _require is_version "a version number (e.g. 17 or 3.6.16)" "$@"; }
require_name()    { _require is_name "a valid name (letters, digits, '.', '_', '-')" "$@"; }
require_path()    { _require is_abs_path "a valid absolute path" "$@"; }
require_secret() {
  local var
  for var in "$@"; do
    is_secret "${!var:-}" || die "Configuration error: $var is missing or invalid (12-128 chars: A-Z a-z 0-9 . _ @ % + = , ^ ~ -)" 2
  done
}

# require_distinct VAR... : all values must be different (e.g. server IPs).
require_distinct() {
  local seen=" " var
  for var in "$@"; do
    [[ "$seen" == *" ${!var} "* ]] && die "Configuration error: $var='${!var}' is used more than once" 2
    seen+="${!var} "
  done
}

# require_file VAR... : the path in VAR must exist as a regular file.
require_file() {
  local var
  for var in "$@"; do
    require_path "$var"
    [[ -f "${!var}" ]] || die "Required file $var='${!var}' does not exist on this server" 2
  done
}

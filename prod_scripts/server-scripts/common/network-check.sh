#!/usr/bin/env bash
# network-check.sh - connectivity checks.

# tcp_check HOST PORT [TIMEOUT_SECONDS]
tcp_check() {
  timeout "${3:-3}" bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

# require_tcp DESCRIPTION HOST PORT
require_tcp() {
  if tcp_check "$2" "$3"; then
    log_ok "Connectivity OK: $1 ($2:$3)"
  else
    die "Cannot connect to $1 at $2:$3 (check the service, firewall and routing)" 1
  fi
}

# http_status URL -> prints the HTTP status code (000 when unreachable)
http_status() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" || true
}

# local_ip_present IP -> true when the IP is assigned to an interface of this server
local_ip_present() {
  ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -xF "$1" >/dev/null
}

# require_local_ip IP DESCRIPTION
# Protects against running a role-specific script on the wrong server.
require_local_ip() {
  local_ip_present "$1" || die "This script must run on $2 ($1), but this server does not own $1. Wrong server or wrong configuration file?" 3
  log_ok "Server identity confirmed: $2 owns $1"
}

# port_in_use PORT -> true when something listens on the TCP port
port_in_use() {
  [[ -n "$(ss -Htln "sport = :$1")" ]]
}

# wait_until TIMEOUT_SECONDS DESCRIPTION COMMAND [ARGS...]
# Re-runs COMMAND every 2 seconds until it succeeds or the timeout expires.
# The timeout is wall-clock time, so slow probes (e.g. etcdctl without quorum) are counted too.
wait_until() {
  local timeout="$1" desc="$2" start=$SECONDS
  shift 2
  log_info "Waiting up to ${timeout}s for: $desc"
  until "$@"; do
    (( SECONDS - start >= timeout )) && { log_warn "Timed out after $((SECONDS - start))s waiting for: $desc"; return 1; }
    sleep 2
  done
  log_ok "$desc (after ~$((SECONDS - start))s)"
}

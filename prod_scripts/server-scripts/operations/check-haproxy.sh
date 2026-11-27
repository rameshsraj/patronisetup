#!/usr/bin/env bash
# check-haproxy.sh
# Run on either HAProxy server (haproxy-node-01 or haproxy-node-02), as root. Read-only.
# Checks the HAProxy service, configuration and listeners, and shows which PostgreSQL server
# is UP in the write backend (must be exactly one: the current primary) and in the read
# backend (healthy replicas).
# Usage: sudo bash check-haproxy.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/haproxy.sh"

pgha_init "haproxy-node-01|haproxy-node-02" "$@"
no_extra_args
haproxy_validate_config

check "haproxy.service is active" systemctl is-active --quiet haproxy
check "Configuration is valid" haproxy -c -q -f "$HAPROXY_CONFIG_PATH"
check "Listening on write port $HAPROXY_WRITE_PORT" tcp_check 127.0.0.1 "$HAPROXY_WRITE_PORT"
check "Listening on read port $HAPROXY_READ_PORT" tcp_check 127.0.0.1 "$HAPROXY_READ_PORT"

log_step "Backend status (proxy server status)"
status="$(haproxy_backend_status || true)"
echo "$status"
write_up="$(awk '$1 == "postgres_write" && $3 == "UP" {print $2}' <<< "$status")"
read_up="$(awk '$1 == "postgres_read" && $3 == "UP" {print $2}' <<< "$status")"
log_info "Write traffic -> ${write_up:-NONE}"
log_info "Read traffic  -> ${read_up:-NONE}"
check "Exactly one PostgreSQL server UP for writes" test "$(grep -c . <<< "$write_up")" -eq 1
[[ -n "$read_up" ]] || log_warn "No replica UP for read traffic (port $HAPROXY_READ_PORT) - reads are unavailable until a replica is healthy"
finish_checks

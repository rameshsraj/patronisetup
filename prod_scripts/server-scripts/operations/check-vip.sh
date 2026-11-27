#!/usr/bin/env bash
# check-vip.sh
# Run on either HAProxy server (haproxy-node-01 or haproxy-node-02), as root. Read-only.
# Shows the Keepalived VRRP state, whether this server holds the VIP, the local HAProxy health
# (same check script Keepalived uses) and whether the VIP accepts connections on the write port.
# Fails when this server holds the VIP while its HAProxy is unhealthy.
# Usage: sudo bash check-vip.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/keepalived.sh"

pgha_init "keepalived-master|keepalived-backup" "$@"
no_extra_args
keepalived_validate_config

healthy=no
"$KEEPALIVED_CHECK_SCRIPT" && healthy=yes
holds=no
vip_local && holds=yes
log_info "Keepalived role: $PGHA_ROLE   VRRP state: $(keepalived_last_state)"
log_info "VIP $VIP/$VIP_PREFIX on this server: $holds   local HAProxy healthy: $healthy"

check "keepalived.service is active" systemctl is-active --quiet keepalived
check "No VIP on this server unless its HAProxy is healthy (VIP: $holds, HAProxy healthy: $healthy)" test "$holds/$healthy" != "yes/no"
check "VIP $VIP accepts connections on port $HAPROXY_WRITE_PORT" tcp_check "$VIP" "$HAPROXY_WRITE_PORT"
finish_checks

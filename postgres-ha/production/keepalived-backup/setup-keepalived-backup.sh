#!/usr/bin/env bash
# setup-keepalived-backup.sh
# Run ONLY on haproxy-node-02 (Keepalived BACKUP), as root, after setup-haproxy-node-02.sh.
# Safe to re-run.
#   1/4 install   - Keepalived from the configured dnf repositories.
#   2/4 configure - VRRP configuration: state BACKUP, priority KEEPALIVED_PRIORITY_BACKUP (lower
#                   than the MASTER), same virtual router id and VIP/prefix on VIP_INTERFACE, PASS
#                   authentication, unicast to haproxy-node-01 and HAProxy health tracking
#                   (KEEPALIVED_CHECK_SCRIPT). This node takes the VIP when the MASTER or its
#                   HAProxy fails.
#                   Tested with "keepalived -t" before it replaces the old file.
#   3/4 start     - enables and starts Keepalived (reload when running), reports the VRRP state.
#   4/4 validate  - service, configuration, health-check script, VIP ownership (an unhealthy node
#                   must NOT hold the VIP) and that the VIP accepts connections on the PostgreSQL
#                   write port.
# Config: production/configuration/keepalived-backup.env
# Usage:  sudo bash setup-keepalived-backup.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/keepalived.sh"

pgha_init keepalived-backup "$@"
no_extra_args
keepalived_validate_config
require_local_ip "$HAPROXY_NODE_02_IP" "haproxy-node-02 (Keepalived BACKUP)"

log_step "1/4 Install Keepalived"
keepalived_install
log_step "2/4 Configure Keepalived (BACKUP)"
keepalived_configure BACKUP "$HAPROXY_NODE_02_IP" "$HAPROXY_NODE_01_IP" "$KEEPALIVED_PRIORITY_BACKUP" haproxy-node-02
log_step "3/4 Start Keepalived"
keepalived_start
log_step "4/4 Validate Keepalived and the VIP"
keepalived_validate BACKUP
log_ok "Keepalived BACKUP setup complete"

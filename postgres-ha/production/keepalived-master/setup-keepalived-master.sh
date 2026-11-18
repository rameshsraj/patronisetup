#!/usr/bin/env bash
# setup-keepalived-master.sh
# Run ONLY on haproxy-node-01 (Keepalived MASTER), as root, after setup-haproxy-node-01.sh.
# Safe to re-run.
#   1/4 install   - Keepalived from the configured dnf repositories.
#   2/4 configure - VRRP configuration: state MASTER, priority KEEPALIVED_PRIORITY_MASTER (higher
#                   than the BACKUP), virtual router id, VIP/prefix on VIP_INTERFACE, PASS
#                   authentication, unicast to haproxy-node-02 and HAProxy health tracking
#                   (KEEPALIVED_CHECK_SCRIPT). An unhealthy HAProxy puts this node into FAULT
#                   state, so the VIP moves to haproxy-node-02.
#                   KEEPALIVED_PREEMPT=yes: the VIP returns here automatically when healthy again.
#                   KEEPALIVED_PREEMPT=no : both nodes use state BACKUP + nopreempt; the VIP stays
#                                           where it is until that node fails.
#                   Tested with "keepalived -t" before it replaces the old file.
#   3/4 start     - enables and starts Keepalived (reload when running), reports the VRRP state.
#   4/4 validate  - service, configuration, health-check script, VIP ownership (a healthy MASTER
#                   with preemption holds the VIP; an unhealthy node must NOT) and that the VIP
#                   accepts connections on the PostgreSQL write port.
# Config: production/configuration/keepalived-master.env
# Usage:  sudo bash setup-keepalived-master.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/keepalived.sh"

pgha_init keepalived-master "$@"
no_extra_args
keepalived_validate_config
require_local_ip "$HAPROXY_NODE_01_IP" "haproxy-node-01 (Keepalived MASTER)"

log_step "1/4 Install Keepalived"
keepalived_install
log_step "2/4 Configure Keepalived (MASTER)"
keepalived_configure MASTER "$HAPROXY_NODE_01_IP" "$HAPROXY_NODE_02_IP" "$KEEPALIVED_PRIORITY_MASTER" haproxy-node-01
log_step "3/4 Start Keepalived"
keepalived_start
log_step "4/4 Validate Keepalived and the VIP"
keepalived_validate MASTER
log_ok "Keepalived MASTER setup complete"

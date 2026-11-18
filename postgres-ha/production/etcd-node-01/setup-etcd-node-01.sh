#!/usr/bin/env bash
# setup-etcd-node-01.sh
# Run ONLY on etcd-node-01, as root. Safe to re-run (idempotent).
#   1/4 install   - etcd binaries (etcd, etcdctl, etcdutl) and the 'etcd' OS user.
#                   Source: ETCD_SOURCE_PATH (local release archive) or the official GitHub
#                   release (SHA256 verified).
#   2/4 configure - etcd configuration for member 'etcd-node-01', data directory and systemd
#                   unit. The member list is the same on all three members. Existing member
#                   data is never modified.
#   3/4 start     - enables and starts etcd. The first member waits for a second member
#                   (quorum = 2 of 3); the script then stops with a hint (exit 0).
#   4/4 validate  - member registration, cluster health, Raft leader, quorum, replication of a
#                   test key to every member and persistent data.
# Initial deployment: run on etcd-node-01, 02 and 03, then re-run on etcd-node-01 to validate it.
# Config: production/configuration/etcd-node-01.env
# Usage:  sudo bash setup-etcd-node-01.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/etcd.sh"

pgha_init etcd-node-01 "$@"
no_extra_args
etcd_validate_config
require_local_ip "$ETCD_NODE_01_IP" etcd-node-01

log_step "1/4 Install etcd"
etcd_install
log_step "2/4 Configure etcd member etcd-node-01"
etcd_configure etcd-node-01 "$ETCD_NODE_01_IP"
log_step "3/4 Start etcd"
etcd_start etcd-node-01 "$ETCD_NODE_01_IP"
if [[ "$(systemctl is-active etcd || true)" != active ]]; then
  log_warn "Validation skipped: etcd-node-01 waits for quorum. Run the setup script on the next etcd member, then re-run this script here."
  exit 0
fi
log_step "4/4 Validate etcd"
etcd_validate etcd-node-01 "$ETCD_NODE_01_IP"
log_ok "etcd-node-01 setup complete"

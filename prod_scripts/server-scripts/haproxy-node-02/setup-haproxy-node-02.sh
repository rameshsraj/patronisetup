#!/usr/bin/env bash
# setup-haproxy-node-02.sh
# Run ONLY on haproxy-node-02, as root, after both PostgreSQL nodes are set up. Safe to re-run.
#   1/4 install   - HAProxy (and socat for the stats socket) from the configured dnf repositories.
#   2/4 configure - writes HAPROXY_CONFIG_PATH: write frontend (HAPROXY_WRITE_PORT -> current
#                   primary, Patroni GET /primary), read frontend (HAPROXY_READ_PORT -> healthy
#                   replicas, GET /replica), both PostgreSQL backends, health checks, logging and
#                   the stats socket. The new file is checked with "haproxy -c" BEFORE it replaces
#                   the old one (old file backed up). Also SELinux/firewalld.
#   3/4 validate  - configuration valid, both PostgreSQL nodes configured and reachable
#                   (PostgreSQL port and Patroni REST API), exactly one node reports primary.
#                   HAProxy is NOT (re)started when this step fails.
#   4/4 start     - enables and starts HAProxy (reload when running); verifies the listeners and
#                   exactly one PostgreSQL server UP in the write backend.
# Config: production/configuration/haproxy-node-02.env
# Usage:  sudo bash setup-haproxy-node-02.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/haproxy.sh"

pgha_init haproxy-node-02 "$@"
no_extra_args
haproxy_validate_config
require_local_ip "$HAPROXY_NODE_02_IP" haproxy-node-02

log_step "1/4 Install HAProxy"
haproxy_install
log_step "2/4 Configure HAProxy"
haproxy_configure haproxy-node-02
log_step "3/4 Validate configuration and PostgreSQL backends"
haproxy_validate haproxy-node-02
finish_checks
log_step "4/4 Start HAProxy"
haproxy_start
log_ok "haproxy-node-02 setup complete - HAProxy is routing PostgreSQL traffic"

#!/usr/bin/env bash
# cluster-status.sh
# Run on either PostgreSQL server (pg-node-01 or pg-node-02), as root. Read-only.
# Shows the Patroni cluster (members, roles, timeline, lag), recent failover history, the
# leader key in etcd, etcd member health and the Patroni REST role of each PostgreSQL node.
# Exit code 0 = one leader and one streaming replica; 1 = degraded.
# Usage: sudo bash cluster-status.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/postgres.sh"

pgha_init "postgres-primary|postgres-secondary" "$@"
no_extra_args
pg_validate_config
pg_this_node

log_step "Patroni cluster '$CLUSTER_NAME'"
patronictl_run list || log_error "patronictl list failed (etcd unreachable?)"
log_step "Failover/switchover history (latest 5)"
patronictl_run history | tail -n 7 || true

log_step "etcd"
for ep in $(pg_etcd_endpoints); do
  if [[ "$(etcd_curl "$ep/health")" == *'"health":"true"'* ]]; then log_ok "healthy: $ep"; else log_warn "NOT healthy: $ep"; fi
done
log_info "Leader key in etcd: $(dcs_leader_key || echo '?')"

log_step "PostgreSQL nodes (Patroni REST API)"
leaders=0; replicas=0
for name in "$PG_PRIMARY_HOSTNAME" "$PG_SECONDARY_HOSTNAME"; do
  ip="$(member_ip "$name")"
  p="$(patroni_status_code "$ip" primary)"; r="$(patroni_status_code "$ip" replica)"
  log_info "$name ($ip): role=$(patroni_role "$ip") state=$(patroni_state "$ip") /primary=$p /replica=$r"
  [[ "$p" == 200 ]] && leaders=$((leaders + 1))
  [[ "$r" == 200 ]] && replicas=$((replicas + 1))
done
check "Exactly one primary" test "$leaders" -eq 1
check "One healthy replica" test "$replicas" -eq 1
finish_checks

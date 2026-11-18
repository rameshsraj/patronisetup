#!/usr/bin/env bash
# check-etcd-quorum.sh
# Run on any etcd server (etcd-node-01, -02 or -03), as root. Read-only.
# Shows the member list, endpoint status (Raft leader, term, DB size) and endpoint health.
# Exit code 0 = quorum available (at least 2 of 3 healthy members and a Raft leader).
# Usage: sudo bash check-etcd-quorum.sh [--config FILE]
set -Eeuo pipefail
source "$(dirname "$(readlink -f "$0")")/../common/common.sh"
source "$PGHA_ROOT/common/etcd.sh"

pgha_init "etcd-node-01|etcd-node-02|etcd-node-03" "$@"
no_extra_args
etcd_validate_config

log_step "Members"
etcdctl_run member list -w table || log_error "member list failed (no quorum?)"
log_step "Endpoint status"
etcdctl_run endpoint status -w table || true

log_step "Endpoint health"
healthy=0
for ep in $(etcd_endpoints | tr ',' ' '); do
  if etcd_endpoint_healthy "$ep"; then log_ok "healthy: $ep"; healthy=$((healthy + 1)); else log_warn "NOT healthy: $ep"; fi
done
status_json="$(etcdctl_run endpoint status -w json 2>/dev/null || true)"
leader="$(json_get "$status_json" "next((e['Endpoint'] for e in d if e['Status']['leader'] == e['Status']['header']['member_id']), '')")"
log_info "Raft leader: ${leader:-none}"

check "Quorum: $healthy of 3 members healthy (2 required)" test "$healthy" -ge 2
check "A Raft leader exists" test -n "$leader"
finish_checks

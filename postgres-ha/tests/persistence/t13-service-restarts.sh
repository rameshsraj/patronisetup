#!/usr/bin/env bash
# T13 - Service and server restarts: PostgreSQL, Patroni, etcd, HAProxy, Keepalived and whole
# servers (containers) are restarted one at a time. The cluster recovers each time without
# failover of the primary, data persists and replication resumes. Includes the rejoin path of
# operations/recover-old-primary.sh (Patroni not running on a replica).
source "$(dirname "$0")/../lib.sh"
test_begin T13 "Service and server restarts (persistence)" \
  "After each restart the cluster is healthy again, the primary keeps its role, replication resumes, data persists"
require_healthy_cluster

pl="$(leader)"; r="$(other_pg "$pl")"
ledger_write before 1000
assert "replica caught up" wait_replicated
step() {   # DESCRIPTION COMMAND...
  local d="$1"; shift
  say "--- $d"
  "$@" >/dev/null 2>&1 || say "command returned non-zero: $*"
  if wait_for 240 "cluster healthy after: $d" cluster_healthy; then actual "$d: recovered in ${WAIT_SECONDS}s"
  else TEST_FAILS=$((TEST_FAILS + 1)); TEST_ACTUAL+=("FAILED: cluster not healthy after: $d"); fi
  assert "primary still $pl after: $d" leader_is "$pl"
  ledger_write "after-$(tr ' /' '--' <<< "$d" | tr -cd 'A-Za-z0-9-')" 100
}

step "restart patroni on replica $r" dexec "$r" systemctl restart patroni
dexec "$r" systemctl stop patroni
expect_exit 0 "operations/recover-old-primary.sh starts Patroni on $r and waits for streaming" \
  dexec "$r" bash "$REMOTE_DIR/operations/recover-old-primary.sh" --yes
step "restart PostgreSQL on replica $r (patronictl restart)" patronictl_on "$pl" restart "$CLUSTER_NAME" "$r" --force
step "restart PostgreSQL on primary $pl (patronictl restart, keeps leadership)" patronictl_on "$pl" restart "$CLUSTER_NAME" "$pl" --force
step "restart etcd on etcd-node-02" dexec etcd-node-02 systemctl restart etcd
step "restart haproxy on haproxy-node-01" dexec haproxy-node-01 systemctl restart haproxy
step "restart haproxy on haproxy-node-02" dexec haproxy-node-02 systemctl restart haproxy
step "restart keepalived on haproxy-node-02 (BACKUP)" dexec haproxy-node-02 systemctl restart keepalived
step "restart keepalived on haproxy-node-01 (MASTER)" dexec haproxy-node-01 systemctl restart keepalived
step "reboot replica server $r" docker restart "pgha-$r"
step "reboot etcd server etcd-node-03" docker restart pgha-etcd-node-03
step "reboot HAProxy server haproxy-node-02" docker restart pgha-haproxy-node-02
assert "VIP on haproxy-node-01" vip_on haproxy-node-01
assert "replica caught up" wait_replicated
test_end

#!/usr/bin/env bash
# T01 - Deployment validation: every server runs its services, all production validation and
# operations scripts pass, the application reaches the primary (write) and replica (read)
# through the VIP, and initial data is replicated.
source "$(dirname "$0")/../lib.sh"
test_begin T01 "Deployment validation" \
  "etcd 3/3 healthy; one Patroni leader + one streaming replica; HAProxy routes writes to the primary and reads to the replica; VIP on the Keepalived MASTER; SSL used; data replicated"
require_healthy_cluster

l="$(leader)"; r="$(other_pg "$l")"
for n in "${ETCD_NODES[@]}"; do
  assert "etcd active and enabled on $n" dexec "$n" bash -c "systemctl is-active --quiet etcd && systemctl is-enabled --quiet etcd"
done
for n in "${PG_NODES[@]}"; do
  assert "patroni active and enabled on $n" dexec "$n" bash -c "systemctl is-active --quiet patroni && systemctl is-enabled --quiet patroni"
done
for n in haproxy-node-01 haproxy-node-02; do
  assert "haproxy + keepalived active and enabled on $n" dexec "$n" bash -c \
    "systemctl is-active --quiet haproxy && systemctl is-enabled --quiet haproxy && systemctl is-active --quiet keepalived && systemctl is-enabled --quiet keepalived"
done

assert "operations/check-etcd-quorum.sh (etcd-node-02)" dexec etcd-node-02 bash "$REMOTE_DIR/operations/check-etcd-quorum.sh"
assert "operations/cluster-status.sh ($l)" dexec "$l" bash "$REMOTE_DIR/operations/cluster-status.sh"
assert "operations/check-replication.sh ($r)" dexec "$r" bash "$REMOTE_DIR/operations/check-replication.sh"
for n in haproxy-node-01 haproxy-node-02; do
  assert "operations/check-haproxy.sh ($n)" dexec "$n" bash "$REMOTE_DIR/operations/check-haproxy.sh"
  assert "operations/check-vip.sh ($n)" dexec "$n" bash "$REMOTE_DIR/operations/check-vip.sh"
done

assert "VIP held by haproxy-node-01 (Keepalived MASTER)" vip_on haproxy-node-01
assert "Write port $HAPROXY_WRITE_PORT reaches the primary ($l)" test "$(app_sql "SELECT host(inet_server_addr())")" == "$(node_ip "$l")"
assert "Read port $HAPROXY_READ_PORT reaches the replica ($r)" test "$(app_sql "$HAPROXY_READ_PORT" "SELECT host(inet_server_addr())")" == "$(node_ip "$r")"
if [[ "$PG_SSL_ENABLED" == yes ]]; then
  assert "Application connection is encrypted (SSL)" test "$(app_sql "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")" == t
  assert "Replication connection is encrypted (SSL)" test "$(node_sql "$l" "SELECT s.ssl FROM pg_stat_ssl s JOIN pg_stat_replication r USING (pid)" postgres)" == t
fi
actual "leader=$l replica=$r VIP=$(vip_holder) write->$(write_target)"

ledger_write initial 1000
assert "replica caught up" wait_replicated
assert "initial rows visible on the replica" test "$(node_sql "$r" "SELECT count(*) FROM pgha_test.ledger WHERE batch = '$(batch initial)'")" == 1000
test_end

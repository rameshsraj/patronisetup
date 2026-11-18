#!/usr/bin/env bash
# T04 - Read/write routing through HAProxy and the VIP: the write port always reaches the
# primary, the read port the replica; writes through the read port fail.
source "$(dirname "$0")/../lib.sh"
test_begin T04 "Read/write routing" \
  "Write port -> primary (not in recovery); read port -> replica (in recovery); write via read port fails; HAProxy on both nodes has exactly one write server UP"
require_healthy_cluster

l="$(leader)"; r="$(other_pg "$l")"
for i in 1 2 3 4 5; do
  w="$(app_sql "SELECT host(inet_server_addr()) || '/' || pg_is_in_recovery()")"
  rd="$(app_sql "$HAPROXY_READ_PORT" "SELECT host(inet_server_addr()) || '/' || pg_is_in_recovery()")"
  assert "connection $i: write port -> $l ($w)" test "$w" == "$(node_ip "$l")/false"
  assert "connection $i: read port -> $r ($rd)" test "$rd" == "$(node_ip "$r")/true"
done
assert_fails "INSERT through the read port fails (read-only)" app_sql "$HAPROXY_READ_PORT" "INSERT INTO pgha_test.ledger (batch, n, payload) VALUES ('T04-must-fail', 1, 'x')"
for n in haproxy-node-01 haproxy-node-02; do
  st="$(dexec "$n" bash -c "source $REMOTE_DIR/common/common.sh && source $REMOTE_DIR/common/haproxy.sh && haproxy_backend_status" | awk '{printf "%s/%s=%s ", $1, $2, $3}')"
  actual "$n backends: $st"
  assert "$n: only $l UP in postgres_write" test "$(grep -o 'postgres_write/[^=]*=UP' <<< "$st")" == "postgres_write/$l=UP"
done
ledger_write routing 100
assert "replica caught up" wait_replicated
test_end

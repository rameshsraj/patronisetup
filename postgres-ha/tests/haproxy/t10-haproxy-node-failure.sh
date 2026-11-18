#!/usr/bin/env bash
# T10 - HAProxy server failure: the server holding the VIP goes down completely. Keepalived on
# the other HAProxy server takes over the VIP; applications keep using the same address.
# When the server returns, the VIP moves back (preemption, KEEPALIVED_PREEMPT=$KEEPALIVED_PREEMPT).
source "$(dirname "$0")/../lib.sh"
test_begin T10 "HAProxy server failure (VIP failover)" \
  "VIP moves to the surviving HAProxy server within seconds; writes through the VIP continue after a short interruption; VIP returns to haproxy-node-01 after recovery (preempt=yes); never on both servers"
require_healthy_cluster

h="$(vip_holder)"; o=haproxy-node-02; [[ "$h" == haproxy-node-02 ]] && o=haproxy-node-01
pl="$(leader)"
ledger_write before 500
writer_start
sleep 2
docker stop "pgha-$h" >/dev/null
on_cleanup "running $h || docker start pgha-$h >/dev/null"
t0=$(date +%s)
assert "VIP moved to $o" wait_for 30 "VIP on $o" vip_on "$o"
actual "VIP on $o $(( $(date +%s) - t0 )) s after $h went down"
assert "writes through the VIP work" wait_for 30 "VIP writable" vip_writable
ledger_write during 500
sleep 2
writer_stop
docker start "pgha-$h" >/dev/null
wait_systemd "$h"
assert "haproxy and keepalived active again on $h" wait_for 60 "$h services" dexec "$h" bash -c "systemctl is-active --quiet haproxy && systemctl is-active --quiet keepalived"
if [[ "$KEEPALIVED_PREEMPT" == yes ]]; then
  assert "VIP returned to haproxy-node-01 (preemption)" wait_for 60 "VIP on haproxy-node-01" vip_on haproxy-node-01
fi
assert "VIP held by exactly one server" test "$(vip_holder | wc -w)" == 1
assert "PostgreSQL leader unchanged ($pl)" leader_is "$pl"
assert "no acknowledged write lost" test "$WRITER_LOST" == 0
assert "replica caught up" wait_replicated
test_end

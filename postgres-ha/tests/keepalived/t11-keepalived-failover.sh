#!/usr/bin/env bash
# T11 - Keepalived failover on service failures of the VIP holder:
#   A) HAProxy service stops -> health-check script fails -> VIP moves to the other server
#   B) Keepalived service stops -> VIP moves to the other server
# After each repair the VIP returns to the MASTER (preempt=yes).
source "$(dirname "$0")/../lib.sh"
test_begin T11 "Keepalived failover (HAProxy / Keepalived service failure)" \
  "HAProxy failure on the VIP holder moves the VIP (health check); Keepalived failure moves the VIP; the VIP returns after repair; writes continue through the VIP"
require_healthy_cluster

m=haproxy-node-01; b=haproxy-node-02
assert "VIP on $m at start" vip_on "$m"
on_cleanup "dexec $m systemctl start haproxy keepalived"
writer_start

say "A) stopping haproxy on $m"
dexec "$m" systemctl stop haproxy
t0=$(date +%s)
assert "VIP moved to $b (HAProxy health check failed on $m)" wait_for 30 "VIP on $b" vip_on "$b"
actual "A) VIP on $b $(( $(date +%s) - t0 )) s after haproxy stopped on $m"
assert "writes through the VIP work" wait_for 30 "VIP writable" vip_writable
ledger_write haproxy-down 200
dexec "$m" systemctl start haproxy
assert "VIP back on $m after haproxy restart" wait_for 60 "VIP on $m" vip_on "$m"

say "B) stopping keepalived on $m"
dexec "$m" systemctl stop keepalived
t0=$(date +%s)
assert "VIP moved to $b (Keepalived stopped on $m)" wait_for 30 "VIP on $b" vip_on "$b"
actual "B) VIP on $b $(( $(date +%s) - t0 )) s after keepalived stopped on $m"
assert "writes through the VIP work" wait_for 30 "VIP writable" vip_writable
ledger_write keepalived-down 200
dexec "$m" systemctl start keepalived
assert "VIP back on $m after keepalived restart" wait_for 60 "VIP on $m" vip_on "$m"

sleep 2
writer_stop
assert "VIP held by exactly one server" test "$(vip_holder | wc -w)" == 1
assert "no acknowledged write lost" test "$WRITER_LOST" == 0
for n in "$m" "$b"; do assert "operations/check-vip.sh ($n)" dexec "$n" bash "$REMOTE_DIR/operations/check-vip.sh"; done
assert "replica caught up" wait_replicated
test_end

#!/usr/bin/env bash
# T05 - Automatic failover: the primary server crashes (container killed). Patroni promotes
# the replica, HAProxy routes writes to it, applications reconnect through the same VIP.
# The old primary stays down; T06 recovers it.
source "$(dirname "$0")/../lib.sh"
test_begin T05 "Automatic failover (primary server crash)" \
  "Replica promoted automatically within ~TTL ($PATRONI_TTL s) + detection; exactly one primary; writes through the VIP resume; data committed before the crash present; timeline increases"
require_healthy_cluster

old="$(leader)"; new="$(other_pg "$old")"
tl_before="$(node_sql "$old" "SELECT timeline_id FROM pg_control_checkpoint()" postgres)"
ledger_write before-crash 2000
assert "replica caught up before the crash" wait_replicated
writer_start
sleep 3
say "CRASH: docker kill pgha-$old (simulated power loss of the primary server)"
docker kill "pgha-$old" >/dev/null
t0=$(date +%s)
assert "$new promoted to primary" wait_for 120 "$new is primary" is_primary "$new"
actual "promotion of $new after $(( $(date +%s) - t0 )) s"
assert "writes through the VIP work again" wait_for 60 "VIP writable" vip_writable
actual "VIP write port usable $(( $(date +%s) - t0 )) s after the crash"
ledger_write after-failover 1000
sleep 3
writer_stop
assert "exactly one primary ($new)" leader_is "$new"
assert "write port now reaches $new" test "$(app_sql "SELECT host(inet_server_addr())")" == "$(node_ip "$new")"
tl_after="$(node_sql "$new" "SELECT timeline_id FROM pg_control_checkpoint()" postgres)"
actual "timeline $tl_before -> $tl_after"
assert "timeline increased" test "$tl_after" -gt "$tl_before"
patronictl_on "$new" history || true
test_end

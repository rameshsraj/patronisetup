#!/usr/bin/env bash
# T12 - Network partition of the primary: the primary server loses its connections to all
# etcd servers and to the replica (nftables drop), while HAProxy can still reach it.
# Expected: the isolated primary demotes itself (cannot renew the leader key), the replica is
# promoted after the leader key expires, HAProxy sends writes only to the new primary - never
# two primaries. After the partition heals, the old primary rejoins as replica (pg_rewind).
source "$(dirname "$0")/../lib.sh"
test_begin T12 "Network partition of the primary (split-brain protection)" \
  "Isolated primary demotes itself; replica promoted; at most one primary at every sample; writes resume through the VIP on the new primary; after healing the old primary rejoins as streaming replica without rebuild"
require_healthy_cluster

old="$(leader)"; new="$(other_pg "$old")"
sys="$(sysid "$old")"
ledger_write before 1000
assert "replica caught up" wait_replicated
writer_start
sleep 2
blocked="$ETCD_NODE_01_IP, $ETCD_NODE_02_IP, $ETCD_NODE_03_IP, $(node_ip "$new")"
say "PARTITION: isolating $old from { $blocked }"
docker exec -i "pgha-$old" nft -f - <<EOF
table inet pgha_partition {
  chain input  { type filter hook input priority 0; policy accept; ip saddr { $blocked } drop; }
  chain output { type filter hook output priority 0; policy accept; ip daddr { $blocked } drop; }
}
EOF
on_cleanup "dexec $old nft delete table inet pgha_partition 2>/dev/null || true"
t0=$(date +%s)

max=0; demoted=""; promoted=""
for i in $(seq 1 150); do
  p="$(primaries)"; c=$(wc -w <<< "$p")
  (( c > max )) && max=$c
  [[ -z "$demoted" && "$p" != *"$old"* ]] && demoted=$(( $(date +%s) - t0 ))
  [[ -z "$promoted" && "$p" == "$new" ]] && promoted=$(( $(date +%s) - t0 ))
  [[ -n "$demoted" && -n "$promoted" ]] && break
  sleep 1
done
actual "isolated primary $old demoted after ${demoted:-never} s; $new promoted after ${promoted:-never} s; max primaries at the same time: $max"
assert "$old demoted itself" test -n "$demoted"
assert "$new promoted" test -n "$promoted"
assert "never two primaries at the same time" test "$max" -le 1
assert_fails "$old rejects a direct write while isolated (stopped or read-only)" \
  node_sql "$old" "CREATE TABLE t12_isolated_write (i int)"
# Demotion stops PostgreSQL first; the shutdown waits for the WAL sender to the unreachable
# replica (wal_sender_timeout, default 60 s) before Patroni restarts it read-only.
old_in_recovery() { [[ "$(node_sql "$old" "SELECT pg_is_in_recovery()" postgres)" == t ]]; }
assert "$old running again read-only (in recovery) while isolated" wait_for 90 "$old read-only" old_in_recovery
actual "$old was back read-only ${WAIT_SECONDS:-?} s after demotion was detected"
assert "writes through the VIP reach $new" wait_for 60 "VIP writable" vip_writable
ledger_write during-partition 500
sleep 2
writer_stop

say "HEAL: removing the partition"
dexec "$old" nft delete table inet pgha_partition
assert "$old rejoined as streaming replica" wait_for 240 "$old streaming" is_streaming_replica "$old"
assert "$old system id unchanged (no rebuild)" test "$(sysid "$old")" == "$sys"
rewind="$(dexec "$old" bash -c "journalctl -u patroni --since '-10min' --no-pager -o cat | grep -iE 'rewind' | tail -3" || true)"
actual "pg_rewind: ${rewind:-not required}"
actual "acknowledged writes missing after the partition: $WRITER_LOST (asynchronous replication: writes acknowledged by the isolated primary before it demoted are not on the new primary)"
assert "replica caught up" wait_replicated
test_end

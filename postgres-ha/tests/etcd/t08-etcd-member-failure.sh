#!/usr/bin/env bash
# T08 - etcd member failure: the etcd server that is currently the Raft leader goes down.
# Quorum (2 of 3) remains: Patroni keeps the same PostgreSQL leader, writes continue. The
# member rejoins with its persisted data after restart.
source "$(dirname "$0")/../lib.sh"
test_begin T08 "etcd member failure" \
  "With 2 of 3 etcd members the cluster keeps working: no PostgreSQL failover, writes succeed, new Raft leader elected; stopped member rejoins with its data and validates"
require_healthy_cluster

pl="$(leader)"
victim="$(raft_leader)"; victim="${victim:-etcd-node-01}"
actual "stopping etcd server $victim (current Raft leader); PostgreSQL leader: $pl"
writer_start
docker stop "pgha-$victim" >/dev/null
on_cleanup "running $victim || docker start pgha-$victim >/dev/null"
assert "2 of 3 etcd members healthy" wait_for 30 "2 healthy members" test "$(etcd_healthy_members)" == 2
assert "new Raft leader elected" wait_for 30 "raft leader" test -n "$(raft_leader)"
actual "new Raft leader: $(raft_leader)"
other_etcd=etcd-node-02; [[ "$victim" == etcd-node-02 ]] && other_etcd=etcd-node-03
assert "operations/check-etcd-quorum.sh reports quorum ($other_etcd)" dexec "$other_etcd" bash "$REMOTE_DIR/operations/check-etcd-quorum.sh"
say "observing for 2 x TTL ($(( 2 * PATRONI_TTL )) s): the PostgreSQL leader must not change"
sleep $(( 2 * PATRONI_TTL ))
assert "PostgreSQL leader unchanged ($pl)" leader_is "$pl"
ledger_write during-etcd-failure 1000
docker start "pgha-$victim" >/dev/null
wait_systemd "$victim"
assert "$victim healthy again" wait_for 60 "$victim healthy" etcd_member_healthy "$victim"
assert "$victim validation (setup-$victim.sh re-run)" dexec "$victim" bash "$REMOTE_DIR/$victim/setup-$victim.sh"
writer_stop
assert "no write outage longer than 2 s" awk -v o="$WRITER_OUTAGE" 'BEGIN { exit !(o <= 2) }'
assert "no acknowledged write lost" test "$WRITER_LOST" == 0
assert "PostgreSQL leader still $pl" leader_is "$pl"
assert "replica caught up" wait_replicated
test_end
